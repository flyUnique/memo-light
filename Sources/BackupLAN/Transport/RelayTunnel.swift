import CryptoKit
import Foundation
import Network
import Security
import os

extension BackupAccessRoute {
    /// Validates the operator's 32-byte hex credential before registering a relay room.
    public static func isValidRelayAccessKey(_ key: String) -> Bool {
        key.utf8.count == 64 && key.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }
}

/// Carries an existing, device-authenticated TLS stream inside a separate TLS connection
/// to the relay. Only room registration is interpreted by the relay.
final class RelayTunnel: Sendable {
    private struct State {
        var listener: NWListener?
        var local: NWConnection?
        var cancelled = false
    }

    private static let queue = DispatchQueue(label: "Memolight.RelayTunnel")
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let remote: NWConnection
    private let onUnexpectedClose: @Sendable () -> Void

    private init(server: String, port: UInt16, trustAnchor: Data?,
                 onUnexpectedClose: @escaping @Sendable () -> Void = {}) throws {
        self.onUnexpectedClose = onUnexpectedClose
        guard let servicePort = NWEndpoint.Port(rawValue: port), port > 0 else {
            throw LANError.relayUnavailable
        }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, server)
        // Internal tests can trust a disposable CA without changing either platform's keychain.
        if let trustAnchor {
            guard let root = SecCertificateCreateWithData(nil, trustAnchor as CFData) else {
                throw LANError.relayUnavailable
            }
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, metadata, complete in
                let trust = sec_trust_copy_ref(metadata).takeRetainedValue()
                let policy = SecPolicyCreateSSL(true, server as CFString)
                let configured = SecTrustSetPolicies(trust, policy) == errSecSuccess &&
                    SecTrustSetAnchorCertificates(trust, [root] as CFArray) == errSecSuccess &&
                    SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess
                complete(configured && SecTrustEvaluateWithError(trust, nil))
            }, Self.queue)
        }
        remote = NWConnection(host: NWEndpoint.Host(server), port: servicePort,
                              using: NWParameters(tls: tls, tcp: NWProtocolTCP.Options()))
    }

    deinit { cancel() }

    static func host(server: String, port: UInt16, room: UUID, ticket: Data, localEndpoint: NWEndpoint,
                     accessKey: String? = nil, trustAnchor: Data? = nil,
                     onUnexpectedClose: @escaping @Sendable () -> Void = {}) async throws -> RelayTunnel {
        guard let accessKey, BackupAccessRoute.isValidRelayAccessKey(accessKey) else {
            throw LANError.relayAccessDenied
        }
        guard ticket.count == 32 else { throw LANError.invalidInvitation }
        let digest = hex(SHA256.hash(data: ticket))
        let tunnel = try RelayTunnel(server: server, port: port, trustAnchor: trustAnchor,
                                     onUnexpectedClose: onUnexpectedClose)
        let request = "MLR1 HOST \(room.uuidString.lowercased()) \(digest) \(accessKey)\n"
        try await tunnel.register(request, expecting: UInt8(ascii: "R"), rejection: .relayAccessDenied)
        // Wait for the matching join before opening the local stream. A TLS listener
        // would otherwise time out its handshake while the user is still scanning.
        tunnel.remote.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak tunnel] data, _, _, error in
            guard let tunnel else { return }
            guard error == nil, data == Data([UInt8(ascii: "M")]) else {
                tunnel.close(unexpected: true)
                return
            }
            tunnel.attach(NWConnection(to: localEndpoint, using: .tcp))
        }
        return tunnel
    }

    static func join(server: String, port: UInt16, room: UUID, ticket: Data,
                     trustAnchor: Data? = nil) async throws -> (RelayTunnel, NWEndpoint) {
        guard ticket.count == 32 else { throw LANError.invalidInvitation }
        let tunnel = try RelayTunnel(server: server, port: port, trustAnchor: trustAnchor)
        let request = "MLR1 JOIN \(room.uuidString.lowercased()) \(hex(ticket))\n"
        try await tunnel.register(request, expecting: UInt8(ascii: "M"), rejection: .invalidInvitation)
        do {
            let endpoint = try await before(LANWire.pairingTimeout) { try await tunnel.listen() }
            return (tunnel, endpoint)
        } catch {
            tunnel.cancel()
            throw error
        }
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func register(_ request: String, expecting status: UInt8, rejection: LANError) async throws {
        remote.stateUpdateHandler = { [weak self] state in
            if case .waiting = state { self?.close(unexpected: true) }
        }
        remote.start(queue: Self.queue)
        do {
            try await before(LANWire.pairingTimeout) {
                try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, any Error>) in
                        self.remote.send(content: Data(request.utf8), completion: .contentProcessed { error in
                            if error != nil {
                                reply.resume(throwing: LANError.relayUnavailable)
                                return
                            }
                            self.remote.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, _, error in
                                if error != nil || data == nil {
                                    reply.resume(throwing: LANError.relayUnavailable)
                                } else if data == Data([status]) {
                                    reply.resume()
                                } else if data == Data([UInt8(ascii: "X")]) {
                                    reply.resume(throwing: rejection)
                                } else {
                                    reply.resume(throwing: LANError.relayUnavailable)
                                }
                            }
                        })
                    }
                } onCancel: { self.cancel() }
            }
        } catch {
            cancel()
            try Task.checkCancellation()
            throw error
        }
    }

    private func listen() async throws -> NWEndpoint {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let (ports, continuation) = AsyncThrowingStream<NWEndpoint.Port, any Error>.makeStream()
        listener.stateUpdateHandler = { [weak listener] status in
            switch status {
            case .ready:
                if let port = listener?.port { continuation.yield(port) }
                continuation.finish()
            case .failed, .waiting, .cancelled:
                continuation.finish(throwing: LANError.relayUnavailable)
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            self.attach(connection)
        }
        try state.withLock {
            guard !$0.cancelled else { throw CancellationError() }
            $0.listener = listener
            listener.start(queue: Self.queue)
        }
        return try await withTaskCancellationHandler {
            var iterator = ports.makeAsyncIterator()
            guard let port = try await iterator.next() else { throw LANError.relayUnavailable }
            return .hostPort(host: "127.0.0.1", port: port)
        } onCancel: { self.cancel() }
    }

    private func attach(_ local: NWConnection) {
        let accepted = state.withLock { state in
            guard !state.cancelled, state.local == nil else { return false }
            state.local = local
            state.listener?.cancel()
            state.listener = nil
            return true
        }
        guard accepted else { local.cancel(); return }
        local.stateUpdateHandler = { [weak self, weak local] status in
            guard let self, let local else { return }
            switch status {
            case .ready:
                self.forward(from: local, to: self.remote)
                self.forward(from: self.remote, to: local)
            case .failed, .waiting, .cancelled:
                self.close(unexpected: true)
            default:
                break
            }
        }
        local.start(queue: Self.queue)
    }

    // Each direction waits for the previous write to drain before reading another block.
    private func forward(from source: NWConnection, to destination: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, ended, error in
            guard let self else { return }
            guard let data, !data.isEmpty, error == nil else { self.close(unexpected: true); return }
            destination.send(content: data, completion: .contentProcessed { [weak self] error in
                if error != nil || ended { self?.close(unexpected: true) }
                else { self?.forward(from: source, to: destination) }
            })
        }
    }

    func cancel() { close(unexpected: false) }

    private func close(unexpected: Bool) {
        let previous = state.withLock { state -> State? in
            guard !state.cancelled else { return nil }
            let previous = state
            state = State(cancelled: true)
            return previous
        }
        if let previous {
            previous.listener?.cancel()
            previous.local?.cancel()
            remote.cancel()
            if unexpected { onUnexpectedClose() }
        }
    }
}
