import BackupCore
import CryptoKit
import Foundation
import Network
import Security
import dnssd

let localNetworkPolicyDenied = Int32(kDNSServiceErr_PolicyDenied)

final class LANWire: Sendable {
    static let version = 3
    static let timeout: Duration = .seconds(30)
    static let pairingTimeout: Duration = .seconds(15)
    static let batchReviewTimeout: Duration = .seconds(90)
    static let batchReplyTimeout: Duration = .seconds(100)
    // Leave room for frame headers below the HarmonyOS receive queue's byte limit.
    static let photoFramesPerWrite = 3
    static let bodyWindow = 192 * 1024
    private static let maxControlSize = 16 * 1024
    private static let queue = DispatchQueue(label: "Memolight.LAN", qos: .userInitiated)
    private let connection: NWConnection
    let webSocket: Bool

    enum Frame: Sendable {
        case control(LANMessage)
        case bytes(Data)
    }

    init(_ connection: NWConnection, webSocket: Bool = false) {
        self.webSocket = webSocket
        self.connection = connection
    }

    static func clientParameters(fingerprint: Data, endpoint: NWEndpoint? = nil) -> NWParameters {
        let tls = tlsOptions()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_verify_block(options, { _, peerTrust, complete in
            let trust = sec_trust_copy_ref(peerTrust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                  let certificate = chain.first else {
                complete(false)
                return
            }
            let digest = Data(SHA256.hash(data: SecCertificateCopyData(certificate) as Data))
            complete(securelyMatches(fingerprint, digest))
        }, queue)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        if case .service = endpoint {
            parameters.includePeerToPeer = true
        }
        return parameters
    }

    static func serverParameters(identity: SecIdentity, advertisesBonjour: Bool = false) throws -> NWParameters {
        let tls = tlsOptions()
        guard let identity = sec_identity_create(identity) else {
            throw LANError.identityUnavailable("TLS")
        }
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.includePeerToPeer = advertisesBonjour
        return parameters
    }

    private static func tlsOptions() -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        // A fresh TLS handshake must verify the invitation's pin on each connection.
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        return tls
    }

    func start() async throws {
        let (states, continuation) = AsyncThrowingStream<Void, any Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: continuation.yield(()); continuation.finish()
            case .failed(let error):
                if case .tls = error {
                    continuation.finish(throwing: LANError.authenticationFailed)
                } else {
                    continuation.finish(throwing: LANError.networkUnavailable)
                }
            case .waiting(.dns(localNetworkPolicyDenied)):
                continuation.finish(throwing: LANError.networkUnavailable)
            case .waiting(.tls):
                continuation.finish(throwing: LANError.authenticationFailed)
            case .cancelled: continuation.finish(throwing: BackupError.disconnected)
            default: break
            }
        }
        connection.start(queue: Self.queue)
        try await withTaskCancellationHandler {
            var iterator = states.makeAsyncIterator()
            guard try await iterator.next() != nil else { throw CancellationError() }
        } onCancel: {
            cancel()
        }
    }

    func cancel() {
        connection.cancel()
    }

    func send(_ message: LANMessage) async throws {
        let bytes = try JSONEncoder().encode(message)
        guard bytes.count <= Self.maxControlSize else { throw LANError.invalidMessage }
        try await send(kind: 1, bytes: bytes)
    }

    func send(probes: [LANMessage]) async throws {
        guard (1...photoProbeGroupLimit).contains(probes.count) else { throw LANError.invalidMessage }
        var packet = Data()
        let encoder = JSONEncoder()
        for probe in probes {
            guard case .probe = probe else { throw LANError.invalidMessage }
            let bytes = try encoder.encode(probe)
            guard bytes.count <= Self.maxControlSize else { throw LANError.invalidMessage }
            Self.appendFrame(kind: 1, bytes: bytes, to: &packet)
        }
        try await send(packet: packet)
    }

    func send(bytes: Data) async throws {
        guard !bytes.isEmpty, bytes.count <= photoChunkSize else { throw LANError.invalidMessage }
        try await send(kind: 2, bytes: bytes)
    }

    func send(photoChunks: [Data]) async throws {
        guard (1...Self.photoFramesPerWrite).contains(photoChunks.count),
              photoChunks.allSatisfy({ !$0.isEmpty && $0.count <= photoChunkSize }) else {
            throw LANError.invalidMessage
        }
        // One transport write carries several complete v3 frames.
        var packet = Data(capacity: photoChunks.reduce(0) { $0 + 5 + $1.count })
        for chunk in photoChunks {
            Self.appendFrame(kind: 2, bytes: chunk, to: &packet)
        }
        try await send(packet: packet)
    }

    private func send(kind: UInt8, bytes: Data) async throws {
        var packet = Data(capacity: bytes.count + 5)
        Self.appendFrame(kind: kind, bytes: bytes, to: &packet)
        try await send(packet: packet)
    }

    private static func appendFrame(kind: UInt8, bytes: Data, to packet: inout Data) {
        let length = UInt32(bytes.count)
        packet.append(contentsOf: [kind, UInt8(truncatingIfNeeded: length >> 24), UInt8(truncatingIfNeeded: length >> 16),
                                   UInt8(truncatingIfNeeded: length >> 8), UInt8(truncatingIfNeeded: length)])
        packet.append(bytes)
    }

    private func send(packet: Data) async throws {
        try await sendRaw(webSocket ? Self.webPacket(packet) : packet)
    }

    func sendRaw(_ packet: Data, final: Bool = false) async throws {
        try await before(Self.timeout) {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    self.connection.send(content: packet, contentContext: final ? .finalMessage : .defaultMessage,
                                         completion: .contentProcessed { error in
                        if error != nil {
                            continuation.resume(throwing: BackupError.disconnected)
                        } else {
                            continuation.resume()
                        }
                    })
                }
            } onCancel: {
                self.cancel()
            }
        }
    }

    func receive(headerTimeout: Duration? = nil) async throws -> Frame {
        let header: Data
        let webMessage: Data?
        if webSocket {
            let bytes = try await receiveWebMessage(headerTimeout: headerTimeout)
            guard bytes.count > 5 else { throw LANError.invalidMessage }
            header = bytes.prefix(5)
            webMessage = bytes
        } else if let headerTimeout {
            webMessage = nil
            header = try await before(headerTimeout) { try await self.readExactly(5) }
        } else {
            webMessage = nil
            // A session may sit idle between user tasks, but a partial header must finish promptly.
            let first = try await readExactly(1)
            let length = try await before(Self.timeout) { try await self.readExactly(4) }
            header = first + length
        }
        let kind = header[header.startIndex]
        let length = header.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
        let limit: Int
        switch kind {
        case 1: limit = Self.maxControlSize
        case 2: limit = photoChunkSize
        default: throw LANError.invalidMessage
        }
        guard length > 0, length <= limit else { throw LANError.invalidMessage }
        let payload: Data
        if let webMessage {
            guard webMessage.count == 5 + length else { throw LANError.invalidMessage }
            payload = webMessage.dropFirst(5)
        } else {
            payload = try await before(Self.timeout) { try await self.readExactly(length) }
        }
        guard kind == 1 else { return .bytes(payload) }
        guard let message = try? JSONDecoder().decode(LANMessage.self, from: payload) else {
            throw LANError.invalidMessage
        }
        return .control(message)
    }

    func receiveControl(headerTimeout: Duration? = nil) async throws -> LANMessage {
        guard case .control(let message) = try await receive(headerTimeout: headerTimeout) else {
            throw LANError.invalidMessage
        }
        return message
    }

    func readExactly(_ length: Int) async throws -> Data {
        try await readNetwork(minimum: length, maximum: length)
    }

    func readNetwork(minimum: Int, maximum: Int) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: minimum, maximumLength: maximum) { data, _, _, error in
                    guard error == nil, let data, data.count >= minimum else {
                        continuation.resume(throwing: BackupError.disconnected)
                        return
                    }
                    continuation.resume(returning: data)
                }
            }
        } onCancel: {
            cancel()
        }
    }
}

func before<T: Sendable>(
    _ duration: Duration,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { tasks in
        tasks.addTask(operation: operation)
        tasks.addTask {
            try await Task.sleep(for: duration)
            throw LANError.timedOut
        }
        defer { tasks.cancelAll() }
        guard let value = try await tasks.next() else { throw CancellationError() }
        return value
    }
}
