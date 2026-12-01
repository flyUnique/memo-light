import BackupCore
import Foundation

public actor LANSession: BackupReceiver {
    private typealias PeerApproval = (requiresBatch: Bool, firstMessage: Task<LANMessage, any Error>)

    public nonisolated let direction: BackupDirection
    public nonisolated let isSender: Bool
    private let wire: LANWire
    private let tunnel: RelayTunnel?
    private var approvalReader: Task<PeerApproval, any Error>?
    private var sessionReader: Task<Void, Never>?
    private var approving = false
    private var active = false
    private var disconnected = false
    private var outgoingBatch: LANBatchUpdate?
    private var pendingRequest: UUID?
    private var replies: AsyncStream<LANMessage>?
    private var replyChannel: AsyncStream<LANMessage>.Continuation?
    private var disconnectWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    private init(wire: LANWire, direction: BackupDirection, isMac: Bool, tunnel: RelayTunnel?) {
        self.tunnel = tunnel
        self.wire = wire
        self.direction = direction
        isSender = (direction == .macToIPhone) == isMac
    }

    deinit {
        tunnel?.cancel()
        wire.cancel()
        approvalReader?.cancel()
        sessionReader?.cancel()
    }

    static func make(wire: LANWire, direction: BackupDirection, isMac: Bool, tunnel: RelayTunnel? = nil) async -> LANSession {
        let session = LANSession(wire: wire, direction: direction, isMac: isMac, tunnel: tunnel)
        await session.readApproval()
        return session
    }

    private func readApproval() {
        approvalReader = Task { [weak self, wire] in
            do {
                let requiresBatch = try await before(.seconds(120)) {
                    guard case .ready(let requiresBatch) = try await wire.receiveControl() else {
                        throw LANError.invalidMessage
                    }
                    return requiresBatch
                }
                // Keep a read active while the local user considers the negotiated role.
                // The first request or reply is handed to the active session after approval.
                let firstMessage = Task { [weak self, wire] in
                    do {
                        return try await wire.receiveControl()
                    } catch {
                        await self?.disconnect()
                        throw error
                    }
                }
                return (requiresBatch, firstMessage)
            } catch {
                await self?.disconnect()
                throw error
            }
        }
    }

    /// Both devices approve the negotiated direction before either can transfer files.
    /// The receiving endpoint supplies a callback to approve or decline each batch.
    public func approve(
        receiver: (any BackupReceiver)? = nil,
        onBatchOffer: (@Sendable (Int) async -> Bool)? = nil,
        onBatchUpdate: @escaping @Sendable (LANBatchUpdate) async -> Void = { _ in }
    ) async throws {
        guard !disconnected else { throw BackupError.disconnected }
        guard !active, !approving, let approvalReader else { throw LANError.sessionBusy }
        guard isSender == (receiver == nil) else { throw LANError.wrongRole }
        let receiving: LANReceivingSession?
        if let receiver {
            guard let onBatchOffer else { throw LANError.batchApprovalRequired }
            receiving = LANReceivingSession(
                wire: wire, receiver: receiver, onBatchOffer: onBatchOffer, onBatchUpdate: onBatchUpdate
            )
        } else {
            receiving = nil
        }
        approving = true
        do {
            let approval = try await withTaskCancellationHandler {
                try await wire.send(.ready(requiresBatch: receiving != nil))
                let approval = try await approvalReader.value
                try Task.checkCancellation()
                return approval
            } onCancel: { [wire] in
                wire.cancel()
            }
            guard !disconnected else { throw BackupError.disconnected }
            guard !isSender || approval.requiresBatch else { throw LANError.batchApprovalRequired }
            self.approvalReader = nil
            active = true
            let firstMessage = approval.firstMessage
            if let receiving {
                sessionReader = Task { [weak self] in
                    if let first = try? await firstMessage.value {
                        try? await receiving.run(startingWith: first)
                    }
                    await self?.disconnect()
                }
            } else {
                let (replies, channel) = AsyncStream<LANMessage>.makeStream(bufferingPolicy: .bufferingOldest(1))
                self.replies = replies
                replyChannel = channel
                sessionReader = Task { [weak self, wire] in
                    if let first = try? await firstMessage.value, await self?.enqueue(first) == true {
                        while let reply = try? await wire.receiveControl(), await self?.enqueue(reply) == true {}
                    }
                    await self?.disconnect()
                }
            }
        } catch {
            disconnect()
            throw error
        }
    }

    public func disconnect() {
        guard !disconnected else { return }
        disconnected = true
        tunnel?.cancel()
        wire.cancel()
        approvalReader?.cancel()
        approvalReader = nil
        sessionReader?.cancel()
        sessionReader = nil
        replyChannel?.finish()
        replyChannel = nil
        for waiter in disconnectWaiters.values { waiter.resume() }
        disconnectWaiters.removeAll()
    }

    public func waitForDisconnect() async {
        let id = UUID()
        await withTaskCancellationHandler {
            guard !disconnected, !Task.isCancelled else { return }
            await withCheckedContinuation { disconnectWaiters[id] = $0 }
        } onCancel: {
            Task { await self.stopWaiting(id: id) }
        }
    }

    private func stopWaiting(id: UUID) {
        disconnectWaiters.removeValue(forKey: id)?.resume()
    }

    private func enqueue(_ message: LANMessage) -> Bool {
        let id: UUID
        switch message {
        case .presence(let reply, _), .committed(let reply, _), .itemError(let reply, _),
             .batchDecision(let reply, _), .batchFinished(let reply):
            id = reply
        default: return false
        }
        guard id == pendingRequest, let replyChannel,
              case .enqueued = replyChannel.yield(message) else { return false }
        return true
    }

    private func reply(timeout: Duration = LANWire.timeout) async throws -> LANMessage {
        guard let replies else { throw BackupError.disconnected }
        let reply = try await before(timeout) {
            var iterator = replies.makeAsyncIterator()
            guard let message = await iterator.next() else { throw BackupError.disconnected }
            return message
        }
        _ = outgoingBatch?.record(reply)
        return reply
    }

    /// Waits for the recipient to approve this batch. An explicit decline leaves the session available.
    public func beginBatch(count: Int) async throws -> Bool {
        guard count > 0, outgoingBatch == nil else { throw LANError.invalidBatch }
        return try await request { id in
            try await wire.send(.offerBatch(id: id, total: count))
            guard case .batchDecision(let reply, let accepted) = try await reply(timeout: LANWire.batchReplyTimeout),
                  reply == id else { throw LANError.invalidMessage }
            if accepted { outgoingBatch = LANBatchUpdate(total: count) }
            return accepted
        }
    }

    /// Reports all item failures, including those that occurred before an item reached the receiver.
    public func finishBatch(failed: Int) async throws {
        guard !disconnected else { throw BackupError.disconnected }
        guard let outgoingBatch, outgoingBatch.canFinish(failed: failed) else { throw LANError.invalidBatch }
        try await request { id in
            try await wire.send(.finishBatch(id: id, failed: failed))
            guard case .batchFinished(let reply) = try await reply(), reply == id else {
                throw LANError.invalidMessage
            }
            self.outgoingBatch = nil
        }
    }

    public func probe(_ photo: PhotoDescriptor) async throws -> PhotoPresence {
        guard photo.isValid else { throw BackupError.invalidDescriptor }
        return try await request(requiresBatch: true) { id in
            try await wire.send(.probe(id: id, photo: photo))
            switch try await reply() {
            case .presence(let reply, let result) where reply == id: return result
            case .itemError(let reply, let failure) where reply == id: throw failure.error
            default: throw LANError.invalidMessage
            }
        }
    }

    public func commit(_ photo: PhotoDescriptor, body: any PhotoBody) async throws -> PhotoCommit {
        guard photo.isValid else { throw BackupError.invalidDescriptor }
        return try await request(requiresBatch: true) { id in
            try await wire.send(.commit(id: id, photo: photo))
            if let sourceFailure = try await sendBody(body, length: photo.byteCount) {
                try await wire.send(.abortBody(id: id))
                guard case .itemError(let reply, _) = try await reply(), reply == id else {
                    throw LANError.invalidMessage
                }
                throw sourceFailure
            }
            try await wire.send(.endBody(id: id))
            switch try await reply() {
            case .committed(let reply, let result) where reply == id: return result
            case .itemError(let reply, let failure) where reply == id: throw failure.error
            default: throw LANError.invalidMessage
            }
        }
    }

    private func sendBody(_ body: any PhotoBody, length: Int64) async throws -> BackupError? {
        var remaining = length
        while true {
            let chunk: Data?
            do {
                try Task.checkCancellation()
                chunk = try await body.read(maxBytes: photoChunkSize)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return error as? BackupError ?? .sourceUnavailable
            }

            guard let chunk else { return remaining == 0 ? nil : .integrity }
            guard !chunk.isEmpty, chunk.count <= photoChunkSize, Int64(chunk.count) <= remaining else {
                return .integrity
            }
            remaining -= Int64(chunk.count)
            try await wire.send(bytes: chunk)
        }
    }

    private func request<T>(requiresBatch: Bool = false, _ work: (UUID) async throws -> T) async throws -> T {
        guard !disconnected, active else { throw BackupError.disconnected }
        guard isSender else { throw LANError.wrongRole }
        if requiresBatch {
            guard let outgoingBatch else { throw LANError.batchApprovalRequired }
            guard outgoingBatch.pending > 0 else { throw LANError.invalidBatch }
        }
        guard pendingRequest == nil else { throw LANError.sessionBusy }
        let id = UUID()
        pendingRequest = id
        defer { pendingRequest = nil }
        do {
            return try await withTaskCancellationHandler {
                try await work(id)
            } onCancel: { [wire] in
                wire.cancel()
            }
        } catch is CancellationError {
            disconnect()
            throw CancellationError()
        } catch let issue as BackupError where issue != .disconnected {
            throw issue
        } catch {
            disconnect()
            throw BackupError.disconnected
        }
    }
}
