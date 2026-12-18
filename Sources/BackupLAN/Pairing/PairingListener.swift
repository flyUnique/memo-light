import BackupCore
import Foundation
import Network

actor PairingListener {
    private(set) var invitation: LANInvitation
    private let listener: NWListener
    private let web: WebTransfer?
    private let bluetoothOnly: Bool
    private let allowsClockCheck: Bool
    private var tunnel: RelayTunnel?
    private var candidates: [UUID: Task<Void, Never>] = [:]
    private var bluetoothSource: NWEndpoint.Port?
    private var pendingBluetoothPeers: [NWEndpoint.Port: NWConnection] = [:]
    private var expiry: Task<Void, Never>?
    private var consumed = false
    private var allowsNearby = false
    private var stopped = false
    private var delivered = false
    private var waiting: CheckedContinuation<LANSession, any Error>?
    private var result: Result<LANSession, any Error>?

    init(invitation: LANInvitation, listener: NWListener, allowsClockCheck: Bool = false,
         bluetoothOnly: Bool = false, web: WebTransfer? = nil) {
        self.allowsClockCheck = allowsClockCheck
        self.web = web
        self.invitation = invitation
        self.listener = listener
        self.bluetoothOnly = bluetoothOnly
    }

    deinit {
        tunnel?.cancel()
        listener.cancel()
        expiry?.cancel()
        for task in candidates.values { task.cancel() }
        for peer in pendingBluetoothPeers.values { peer.cancel() }
    }

    func listen(advertise: Bool, link: LANSubnet? = nil) async throws -> UInt16 {
        let (states, continuation) = AsyncThrowingStream<Void, any Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                if advertise {
                    Task { await self?.publishService(link: link) }
                } else {
                    continuation.yield(())
                    continuation.finish()
                }
            case .waiting(.posix(.EADDRNOTAVAIL)), .failed(.posix(.EADDRNOTAVAIL)):
                continuation.finish(throwing: NWError.posix(.EADDRNOTAVAIL))
            case .waiting(.dns(localNetworkPolicyDenied)), .failed:
                continuation.finish(throwing: LANError.networkUnavailable)
                Task { await self?.fail(LANError.networkUnavailable) }
            case .cancelled:
                continuation.finish(throwing: CancellationError())
            default:
                break
            }
        }
        if advertise {
            listener.serviceRegistrationUpdateHandler = { [weak self] change in
                guard case .add(.service(let name, _, _, _)) = change else { return }
                Task {
                    guard let expected = await self?.invitation.serviceName, name == expected else { return }
                    continuation.yield(())
                    continuation.finish()
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task {
                guard let self else {
                    connection.cancel()
                    return
                }
                await self.admit(connection)
            }
        }
        listener.start(queue: DispatchQueue(label: "Memolight.Bonjour"))
        try await before(LANWire.pairingTimeout) {
            var iterator = states.makeAsyncIterator()
            guard try await iterator.next() != nil else { throw CancellationError() }
        }
        expiry = Task { [weak self, invitation] in
            do {
                try await Task.sleep(for: .seconds(max(0, invitation.expiresAt.timeIntervalSinceNow)))
                await self?.fail(LANError.invitationExpired)
            } catch {}
        }
        try Task.checkCancellation()
        guard let port = listener.port?.rawValue, port > 0 else { throw LANError.networkUnavailable }
        return port
    }

    // The system assigns the temporary port only when ready. Publish that same ID in Bonjour and the QR.
    private func publishService(link: LANSubnet?) {
        guard !stopped, listener.service == nil, let port = listener.port else { return }
        if let link {
            invitation = LANInvitation(id: link.serviceID(invitation.id, port: port.rawValue), token: invitation.token,
                                       fingerprint: invitation.fingerprint, expiresAt: invitation.expiresAt)
        }
        listener.service = NWListener.Service(name: invitation.serviceName, type: LANInvitation.serviceType, domain: "local.")
    }

    func registerRelay(
        host: String, port: UInt16, ticket: Data, accessKey: String, localEndpoint: NWEndpoint, trustAnchor: Data?
    ) async throws {
        let relay = try await RelayTunnel.host(server: host, port: port, room: invitation.id, ticket: ticket,
                                              localEndpoint: localEndpoint, accessKey: accessKey, trustAnchor: trustAnchor) {
            [weak self] in Task { await self?.fail(LANError.relayUnavailable) }
        }
        guard !stopped, !Task.isCancelled else {
            relay.cancel()
            try Task.checkCancellation()
            if case .failure(let error) = result { throw error }
            throw LANError.relayUnavailable
        }
        tunnel = relay
    }

    func accept() async throws -> LANSession {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            if delivered { throw LANError.invitationUsed }
            if waiting != nil { throw LANError.sessionBusy }
            if let result {
                let session = try result.get()
                delivered = true
                self.result = nil
                return session
            }
            return try await withCheckedThrowingContinuation { waiting = $0 }
        } onCancel: {
            Task { await self.cancel() }
        }
    }

    func cancel() async {
        if case .success(let session) = result {
            result = .failure(CancellationError())
            await session.disconnect()
        } else {
            fail(CancellationError())
        }
    }

    private func admit(_ connection: NWConnection) {
        guard !stopped, !consumed, candidates.count < 8 else {
            connection.cancel()
            return
        }
        if let web, !web.network.permits(connection.endpoint) {
            connection.cancel()
            return
        }
        guard bluetoothOnly else {
            authenticateCandidate(connection)
            return
        }
        guard let source = Self.loopbackPort(connection.endpoint) else { connection.cancel(); return }
        if source == bluetoothSource {
            bluetoothSource = nil
            authenticateCandidate(connection)
        } else if bluetoothSource == nil, pendingBluetoothPeers.count < 8, pendingBluetoothPeers[source] == nil {
            // The listener may see accept before the bridge reports its ready TCP source.
            pendingBluetoothPeers[source] = connection
        } else {
            connection.cancel()
        }
    }

    func authorizeBluetoothBridge(from source: NWEndpoint) -> Bool {
        guard bluetoothOnly, !stopped, !consumed, candidates.count < 8,
              let port = Self.loopbackPort(source) else { return false }
        let accepted = pendingBluetoothPeers.removeValue(forKey: port)
        for peer in pendingBluetoothPeers.values { peer.cancel() }
        pendingBluetoothPeers.removeAll(keepingCapacity: true)
        bluetoothSource = accepted == nil ? port : nil
        if let accepted { authenticateCandidate(accepted) }
        return true
    }

    private static func loopbackPort(_ endpoint: NWEndpoint) -> NWEndpoint.Port? {
        guard case .hostPort(let address, let port) = endpoint, address == "127.0.0.1", port != .any else { return nil }
        return port
    }

    private func authenticateCandidate(_ connection: NWConnection) {
        let id = UUID()
        let web = self.web
        let port = listener.port?.rawValue
        let wire = LANWire(connection, webSocket: web != nil)
        candidates[id] = Task { [weak self] in
            do {
                let request = try await before(web == nil ? .seconds(5) : LANWire.pairingTimeout) { [weak self] () -> LANMessage? in
                    try await wire.start()
                    if let web {
                        guard let port, try await web.upgrade(wire, port: port) else { return nil }
                    }
                    let first = try await wire.receiveControl()
                    guard case .checkInvitation(let version, let id, let expiry) = first else { return first }
                    guard await self?.isCurrent(version: version, id: id, expiresAt: expiry) == true else {
                        try await wire.send(.expiredInvitation)
                        return nil
                    }
                    try await wire.send(.invitationCurrent(id: id, expiresAt: expiry))
                    // The same candidate, deadline and one-use credential still govern the actual hello.
                    return try await wire.receiveControl()
                }
                guard let request, let self else {
                    await self?.removeCandidate(id)
                    wire.cancel()
                    return
                }
                try await self.authenticate(request, wire: wire, id: id)
            } catch {
                wire.cancel()
                await self?.removeCandidate(id)
            }
        }
    }

    private func isCurrent(version: Int, id: String, expiresAt: Int64) -> Bool {
        allowsClockCheck && !stopped && !consumed && version == LANWire.version &&
            id == invitation.id.uuidString.lowercased() &&
            expiresAt == Int64(invitation.expiresAt.timeIntervalSince1970) && invitation.expiresAt > Date()
    }

    func allowNearby() {
        if !stopped && !consumed { allowsNearby = true }
    }

    private func authenticate(_ request: LANMessage, wire: LANWire, id: UUID) async throws {
        guard !stopped, !consumed else { throw LANError.invitationUsed }
        let version: Int
        let verificationCode: String?
        switch request {
        case let .hello(receivedVersion, token):
            guard securelyMatches(invitation.token, token) else {
                try await wire.send(.rejectedInvitation)
                throw LANError.authenticationFailed
            }
            version = receivedVersion
            verificationCode = nil
        case let .nearbyHello(receivedVersion, nonce):
            guard allowsNearby, nonce.count == 32 else {
                try await wire.send(.rejectedInvitation)
                throw LANError.authenticationFailed
            }
            version = receivedVersion
            verificationCode = try NearbyOffer(invitation: invitation, psm: 0).verificationCode(nonce: nonce)
        default:
            throw LANError.invalidMessage
        }
        guard version == LANWire.version else {
            try await wire.send(.incompatibleVersion)
            throw LANError.incompatibleVersion
        }
        guard invitation.expiresAt > Date() else {
            try? await wire.send(.expiredInvitation)
            fail(LANError.invitationExpired)
            throw LANError.invitationExpired
        }
        // Only the accepted invitation may reach the two-device confirmation screen.
        consumed = true
        expiry?.cancel()
        do {
            try await wire.send(.accepted(version: version))
            try Task.checkCancellation()
            let session = await LANSession.make(wire: wire, displayID: invitation.nearbyDisplayID, tunnel: tunnel, nearbyCode: verificationCode)
            guard !stopped else {
                await session.disconnect()
                throw CancellationError()
            }
            tunnel = nil // The accepted session now owns the relay until disconnect.
            candidates.removeValue(forKey: id)
            finish(.success(session))
        } catch {
            fail(error)
            throw error
        }
    }

    private func removeCandidate(_ id: UUID) {
        candidates.removeValue(forKey: id)
    }

    private func fail(_ error: any Error) {
        guard !stopped else { return }
        finish(.failure(error))
    }

    private func finish(_ outcome: Result<LANSession, any Error>) {
        stopped = true
        tunnel?.cancel()
        tunnel = nil
        listener.cancel()
        expiry?.cancel()
        expiry = nil
        for task in candidates.values { task.cancel() }
        candidates.removeAll()
        bluetoothSource = nil
        for peer in pendingBluetoothPeers.values { peer.cancel() }
        pendingBluetoothPeers.removeAll()
        if let waiting {
            self.waiting = nil
            if case .success = outcome { delivered = true } else { result = outcome }
            waiting.resume(with: outcome)
        } else {
            result = outcome
        }
    }
}
