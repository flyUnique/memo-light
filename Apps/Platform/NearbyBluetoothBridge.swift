import CoreBluetooth
import Foundation
import Network

/// Connects one L2CAP byte stream to a loopback TLS connection. Both directions
/// wait for the destination to drain before reading another bounded block.
@MainActor
final class NearbyBluetoothBridge: NSObject, @preconcurrency StreamDelegate {
    private static let blockSize = 16 * 1024
    private static let loopback: NWEndpoint.Host = "127.0.0.1"

    private let channel: CBL2CAPChannel?
    private let input: InputStream
    private let output: OutputStream
    private let onClose: @MainActor () -> Void
    private var listener: NWListener?
    private var listening: CheckedContinuation<NWEndpoint, any Error>?
    private var connection: NWConnection?
    private var authorizeSource: (@MainActor (NWEndpoint) async -> Bool)?
    private var authorizationTask: Task<Void, Never>?
    private var closed = false
    private var startedStreams = false

    private var bluetoothReadBuffer = [UInt8](repeating: 0, count: blockSize)
    private var sendingToTCP = false
    private var bluetoothInputEnded = false
    private var finishedSendingToTCP = false

    private var readingTCP = false
    private var pendingBluetoothWrite: Data?
    private var bluetoothWriteOffset = 0
    private var tcpInputEnded = false
    private var finishedSendingToBluetooth = false

    init(input: InputStream, output: OutputStream, channel: CBL2CAPChannel? = nil,
         onClose: @escaping @MainActor () -> Void) {
        self.input = input
        self.output = output
        self.channel = channel
        self.onClose = onClose
    }

    convenience init?(channel: CBL2CAPChannel, onClose: @escaping @MainActor () -> Void) {
        guard let input = channel.inputStream, let output = channel.outputStream else {
            Self.reject(channel)
            return nil
        }
        self.init(input: input, output: output, channel: channel, onClose: onClose)
    }

    isolated deinit { cancel() }

    static func reject(_ channel: CBL2CAPChannel) {
        channel.inputStream?.close()
        channel.outputStream?.close()
    }

    static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, let port) = endpoint else { return false }
        return host == loopback && port != .any
    }

    func connect(to endpoint: NWEndpoint, authorize: @escaping @MainActor (NWEndpoint) async -> Bool) {
        guard Self.isLoopback(endpoint) else { close(notify: true); return }
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        attach(NWConnection(to: endpoint, using: parameters), authorize: authorize)
    }

    func listen() async throws -> NWEndpoint {
        guard !closed, listener == nil, connection == nil else { throw NearbyBluetoothError.connectionFailed }
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.requiredLocalEndpoint = .hostPort(host: Self.loopback, port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            MainActor.assumeIsolated {
                guard let self, let listener, self.listener === listener else { return }
                switch state {
                case .ready:
                    guard let port = listener.port else { self.close(notify: true); return }
                    let reply = self.listening
                    self.listening = nil
                    reply?.resume(returning: .hostPort(host: Self.loopback, port: port))
                case .failed, .waiting, .cancelled:
                    self.close(notify: true)
                default:
                    break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self else { connection.cancel(); return }
                self.attach(connection)
            }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { reply in
                guard !Task.isCancelled else {
                    cancel()
                    reply.resume(throwing: CancellationError())
                    return
                }
                listening = reply
                listener.start(queue: .main)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel() }
        }
    }

    func cancel() { close(notify: false) }

    private func attach(_ connection: NWConnection, authorize: (@MainActor (NWEndpoint) async -> Bool)? = nil) {
        guard !closed, self.connection == nil else { connection.cancel(); return }
        self.connection = connection
        authorizeSource = authorize
        let listener = self.listener
        self.listener = nil
        listener?.cancel()
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            MainActor.assumeIsolated {
                guard let self, let connection, self.connection === connection else { return }
                switch state {
                case .ready:
                    self.startForwarding(using: connection)
                case .failed, .waiting, .cancelled:
                    self.close(notify: true)
                default:
                    break
                }
            }
        }
        connection.start(queue: .main)
    }

    private func startForwarding(using connection: NWConnection) {
        guard !startedStreams, authorizationTask == nil else { return }
        guard let authorizeSource else { startStreams(); return }
        self.authorizeSource = nil
        // Read the assigned TCP source before forwarding the peer's first TLS bytes.
        guard let source = connection.currentPath?.localEndpoint, Self.isLoopback(source) else {
            close(notify: true)
            return
        }
        authorizationTask = Task { [weak self, weak connection] in
            guard !Task.isCancelled else { return }
            let accepted = await authorizeSource(source)
            guard !Task.isCancelled, let self, let connection, self.connection === connection else { return }
            self.authorizationTask = nil
            if accepted {
                self.startStreams()
            } else {
                self.close(notify: true)
            }
        }
    }

    private func startStreams() {
        startedStreams = true
        for stream in [input as Stream, output as Stream] {
            stream.delegate = self
            stream.schedule(in: .main, forMode: .common)
            stream.open()
        }
        readBluetooth()
        readTCP()
    }

    // Core Bluetooth streams and Network callbacks are both scheduled on the main queue.
    func stream(_ stream: Stream, handle event: Stream.Event) {
        guard !closed else { return }
        switch event {
        case .hasBytesAvailable:
            readBluetooth()
        case .hasSpaceAvailable:
            writeBluetooth()
        case .endEncountered where stream === input:
            bluetoothInputEnded = true
            readBluetooth()
        case .endEncountered, .errorOccurred:
            close(notify: true)
        default:
            break
        }
    }

    private func readBluetooth() {
        guard let connection, !sendingToTCP, !finishedSendingToTCP else { return }
        if input.hasBytesAvailable {
            let count = input.read(&bluetoothReadBuffer, maxLength: Self.blockSize)
            if count < 0 {
                close(notify: true)
                return
            }
            if count > 0 {
                let bytes = Data(bluetoothReadBuffer.prefix(count))
                sendToTCP(bytes, final: false, using: connection)
                return
            }
            bluetoothInputEnded = true
        }
        if bluetoothInputEnded {
            sendToTCP(nil, final: true, using: connection)
        }
    }

    private func sendToTCP(_ data: Data?, final: Bool, using connection: NWConnection) {
        sendingToTCP = true
        connection.send(content: data, contentContext: final ? .finalMessage : .defaultMessage,
                        isComplete: true, completion: .contentProcessed { [weak self] error in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                self.sendingToTCP = false
                guard error == nil else { self.close(notify: true); return }
                if final {
                    self.finishedSendingToTCP = true
                    self.closeIfDrained()
                } else {
                    self.readBluetooth()
                }
            }
        })
    }

    private func readTCP() {
        guard let connection, !readingTCP, pendingBluetoothWrite == nil, !tcpInputEnded else { return }
        readingTCP = true
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.blockSize) { [weak self] data, _, ended, error in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                self.readingTCP = false
                guard error == nil else { self.close(notify: true); return }
                self.tcpInputEnded = ended
                if let data, !data.isEmpty { self.pendingBluetoothWrite = data }
                self.writeBluetooth()
            }
        }
    }

    private func writeBluetooth() {
        guard !finishedSendingToBluetooth else { return }
        if let bytes = pendingBluetoothWrite {
            while bluetoothWriteOffset < bytes.count, output.hasSpaceAvailable {
                let written = bytes.withUnsafeBytes { buffer in
                    guard let address = buffer.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                    return output.write(address.advanced(by: bluetoothWriteOffset),
                                        maxLength: bytes.count - bluetoothWriteOffset)
                }
                if written < 0 {
                    close(notify: true)
                    return
                }
                guard written > 0 else { return }
                bluetoothWriteOffset += written
            }
            guard bluetoothWriteOffset == bytes.count else { return }
            pendingBluetoothWrite = nil
            bluetoothWriteOffset = 0
        }
        if tcpInputEnded {
            finishedSendingToBluetooth = true
            output.close()
            closeIfDrained()
        } else {
            readTCP()
        }
    }

    private func closeIfDrained() {
        if finishedSendingToTCP && finishedSendingToBluetooth {
            close(notify: true)
        }
    }

    private func close(notify: Bool) {
        guard !closed else { return }
        closed = true
        listener?.cancel()
        listener = nil
        authorizeSource = nil
        authorizationTask?.cancel()
        authorizationTask = nil
        connection?.cancel()
        connection = nil
        for stream in [input as Stream, output as Stream] {
            stream.delegate = nil
            if startedStreams { stream.remove(from: .main, forMode: .common) }
            stream.close()
        }
        pendingBluetoothWrite = nil
        let reply = listening
        listening = nil
        reply?.resume(throwing: notify ? NearbyBluetoothError.connectionFailed : CancellationError())
        if notify { onClose() }
    }
}
