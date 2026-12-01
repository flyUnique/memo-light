#if os(macOS)
import BackupCore
import Foundation
import Network

public actor LANHost {
    public nonisolated let invitation: LANInvitation
    private let listener: NWListener
    private let direction: BackupDirection
    private var candidates: [UUID: Task<Void, Never>] = [:]
    private var expiry: Task<Void, Never>?
    private var consumed = false
    private var stopped = false
    private var delivered = false
    private var waiting: CheckedContinuation<LANSession, any Error>?
    private var result: Result<LANSession, any Error>?

    private init(invitation: LANInvitation, listener: NWListener, direction: BackupDirection) {
        self.invitation = invitation
        self.listener = listener
        self.direction = direction
    }

    deinit {
        listener.cancel()
        expiry?.cancel()
        for task in candidates.values { task.cancel() }
    }

    public static func start(direction: BackupDirection) async throws -> LANHost {
        try await start(direction: direction, identity: TLSIdentity.installation(), advertise: true)
    }

    static func start(direction: BackupDirection, identity: TLSIdentity, advertise: Bool) async throws -> LANHost {
        let invitation = try LANInvitation.make(fingerprint: identity.fingerprint)
        let params = try LANWire.serverParameters(identity: identity.identity)
        if !advertise {
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        }
        let listener = try NWListener(using: params)
        if advertise {
            listener.service = NWListener.Service(name: invitation.serviceName, type: LANInvitation.serviceType, domain: "local.")
        }
        let host = LANHost(invitation: invitation, listener: listener, direction: direction)
        do {
            try await host.listen(advertise: advertise)
            return host
        } catch {
            await host.cancel()
            throw error
        }
    }

    var loopbackEndpoint: NWEndpoint {
        .hostPort(host: "127.0.0.1", port: listener.port ?? .any)
    }

    private func listen(advertise: Bool) async throws {
        let (states, continuation) = AsyncThrowingStream<Void, any Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready where !advertise:
                continuation.yield(())
                continuation.finish()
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
            let expectedName = invitation.serviceName
            listener.serviceRegistrationUpdateHandler = { change in
                if case .add(.service(let name, _, _, _)) = change, name == expectedName {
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
    }

    public func accept() async throws -> LANSession {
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

    public func cancel() async {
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
        let id = UUID()
        let wire = LANWire(connection)
        candidates[id] = Task { [weak self] in
            do {
                let request = try await before(.seconds(5)) {
                    try await wire.start()
                    return try await wire.receiveControl()
                }
                guard let self else {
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

    private func authenticate(_ request: LANMessage, wire: LANWire, id: UUID) async throws {
        guard !stopped, !consumed else { throw LANError.invitationUsed }
        guard case .hello(let version, let token) = request else { throw LANError.invalidMessage }
        guard securelyMatches(invitation.token, token) else {
            try await wire.send(.rejectedInvitation)
            throw LANError.authenticationFailed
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
        // The token is consumed atomically before any suspension can admit another connection.
        consumed = true
        expiry?.cancel()
        do {
            try await wire.send(.accepted(version: version, direction: direction))
            try Task.checkCancellation()
            let session = await LANSession.make(wire: wire, direction: direction, isMac: true)
            guard !stopped else {
                await session.disconnect()
                throw CancellationError()
            }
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
        listener.cancel()
        expiry?.cancel()
        expiry = nil
        for task in candidates.values { task.cancel() }
        candidates.removeAll()
        if let waiting {
            self.waiting = nil
            if case .success = outcome { delivered = true } else { result = outcome }
            waiting.resume(with: outcome)
        } else {
            result = outcome
        }
    }
}
#endif
