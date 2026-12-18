import BackupCore
import Foundation

public actor LANSession: BackupReceiver, GroupedPhotoReceiver {
    package private(set) var commitWindow = 1
    private var bodyReceipts = false
    private typealias PeerApproval = (
        requiresBatch: Bool, commitWindow: Int, bodyReceipts: Bool, firstMessage: Task<LANMessage, any Error>
    )

    private enum Batch {
        case idle
        case offering
        case sending(LANBatchUpdate)
        case reviewing(id: UUID)
        case receiving(LANBatchUpdate)
    }

    private enum Request {
        case offer(count: Int)
        case finish(failed: Int)
        case probe, commit
    }

    private struct PendingRequest {
        let ids: [UUID]
        let kind: Request
        let response: (stream: AsyncStream<LANMessage>, continuation: AsyncStream<LANMessage>.Continuation)
        var delivered = 0
        var bodiesSent = 0
        var expectedBodyOffset: Int64?
        var sourceFailures: [UUID: BackupError] = [:]
        var commitReplies: [Result<PhotoCommit, BackupError>] = []
        var probeReplies: [Result<PhotoPresence, BackupError>] = []

        init(kind: Request, count: Int) {
            self.kind = kind
            ids = (0..<count).map { _ in UUID() }
            response = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(count))
        }
    }

    /// The public invitation prefix shown in device lists is valid for one connection only.
    public nonisolated let displayID: String
    public private(set) var reviewDeadline: ContinuousClock.Instant?
    public private(set) var reviewExpired = false
    public nonisolated let nearbyVerificationCode: String?
    private let wire: LANWire
    private let tunnel: RelayTunnel?
    private var approvalReader: Task<PeerApproval, any Error>?
    private var sessionReader: Task<Void, Never>?
    private var reviewTask: Task<Void, Never>?
    private var finishedUpdate: Task<Void, Never>?
    private var approving = false
    private var active = false
    private var disconnected = false
    private var batch: Batch = .idle
    private var lastClosingResponse: Task<Void, any Error>?
    private var pendingRequest: PendingRequest?
    private var disconnectWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    private init(wire: LANWire, displayID: String, tunnel: RelayTunnel?, nearbyCode: String?) {
        self.displayID = displayID
        nearbyVerificationCode = nearbyCode
        self.tunnel = tunnel
        self.wire = wire
    }

    deinit {
        tunnel?.cancel()
        wire.cancel()
        approvalReader?.cancel()
        sessionReader?.cancel()
        reviewTask?.cancel()
    }

    static func make(wire: LANWire, displayID: String, tunnel: RelayTunnel? = nil, nearbyCode: String? = nil) async -> LANSession {
        let session = LANSession(wire: wire, displayID: displayID, tunnel: tunnel, nearbyCode: nearbyCode)
        await session.readApproval()
        return session
    }

    private func readApproval() {
        approvalReader = Task { [weak self, wire] in
            do {
                let (requiresBatch, window, bodyReceipts) = try await before(.seconds(120)) {
                    guard case .ready(let requiresBatch, let window, let bodyWindow, let stream) = try await wire.receiveControl() else {
                        throw LANError.invalidMessage
                    }
                    return (requiresBatch, window?.value == photoProbeGroupLimit ? photoProbeGroupLimit : 1,
                            bodyWindow?.value == LANWire.bodyWindow && stream?.value != true)
                }
                // Keep a read active until the local endpoint is ready.
                // The first request or reply is handed to the active session after approval.
                let firstMessage = Task { [weak self, wire] in
                    do {
                        return try await wire.receiveControl()
                    } catch {
                        await self?.disconnect()
                        throw error
                    }
                }
                return (requiresBatch, window, bodyReceipts, firstMessage)
            } catch {
                await self?.disconnect()
                throw error
            }
        }
    }

    /// Installs the local recipient for future offers. Either peer can initiate the next batch.
    public func approve(
        receiver: any BackupReceiver,
        onBatchOffer: @escaping @Sendable (Int) async -> Bool,
        onBatchUpdate: @escaping @Sendable (LANBatchUpdate) async -> Void = { _ in }
    ) async throws {
        try await approve(receiver: receiver, onBatchOffer: onBatchOffer, onPhotoProgress: nil, onBatchUpdate: onBatchUpdate)
    }

    /// Also reports the receiving photo's local stages, clearing them when its result is known.
    public func approve(
        receiver: any BackupReceiver,
        onBatchOffer: @escaping @Sendable (Int) async -> Bool,
        onPhotoProgress: PhotoProgressObserver?,
        onBatchUpdate: @escaping @Sendable (LANBatchUpdate) async -> Void = { _ in }
    ) async throws {
        try await approve(
            receiver: receiver,
            onBatchDecision: { await onBatchOffer($0) ? .accept : .decline },
            onPhotoProgress: onPhotoProgress,
            onBatchUpdate: onBatchUpdate
        )
    }

    /// Lets a receiver with other sessions distinguish unavailable capacity from a user's decline.
    public func approve(
        receiver: any BackupReceiver,
        onBatchDecision: @escaping @Sendable (Int) async -> LANBatchDecision,
        onPhotoProgress: PhotoProgressObserver? = nil,
        onBatchUpdate: @escaping @Sendable (LANBatchUpdate) async -> Void = { _ in }
    ) async throws {
        guard !disconnected else { throw BackupError.disconnected }
        guard !active, !approving, let approvalReader else { throw LANError.sessionBusy }
        let receiving = LANReceivingSession(
            wire: wire, receiver: receiver, onBatchOffer: onBatchDecision,
            onPhotoProgress: onPhotoProgress, onBatchUpdate: onBatchUpdate
        )
        approving = true
        do {
            let approval = try await withTaskCancellationHandler {
                // When both readers pull from their transport, TCP already provides backpressure.
                try await wire.send(.ready(requiresBatch: true, commitWindow: .init(photoProbeGroupLimit),
                                           bodyWindow: .init(LANWire.bodyWindow), bodyStream: .init(true)))
                let approval = try await approvalReader.value
                try Task.checkCancellation()
                return approval
            } onCancel: { [wire] in
                wire.cancel()
            }
            guard !disconnected else { throw BackupError.disconnected }
            guard approval.requiresBatch else { throw LANError.batchApprovalRequired }
            commitWindow = approval.commitWindow
            bodyReceipts = approval.bodyReceipts
            self.approvalReader = nil
            active = true
            let firstMessage = approval.firstMessage
            sessionReader = Task { [weak self, wire] in
                do {
                    var message = try await firstMessage.value
                    while !Task.isCancelled {
                        try await self?.handle(message, receiving: receiving)
                        message = try await wire.receiveControl()
                    }
                } catch {}
                await self?.disconnect()
            }
        } catch {
            disconnect()
            throw error
        }
    }

    public func disconnect() {
        guard !disconnected else { return }
        disconnected = true
        reviewDeadline = nil
        tunnel?.cancel()
        wire.cancel()
        approvalReader?.cancel()
        approvalReader = nil
        sessionReader?.cancel()
        sessionReader = nil
        reviewTask?.cancel()
        reviewTask = nil
        pendingRequest?.response.continuation.finish()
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

    /// The session loop owns the wire reader. A photo body temporarily borrows it until its end frame.
    private func handle(_ message: LANMessage, receiving: LANReceivingSession) async throws {
        switch message {
        case .offerBatch(let id, let total):
            guard total > 0 else { throw LANError.invalidMessage }
            if case .offering = batch {
                try await wire.send(.batchBusy(id: id))
                return
            }
            guard case .idle = batch else { throw LANError.invalidMessage }
            batch = .reviewing(id: id)
            // Keep the single reader running to detect a disconnect or a premature photo during review.
            reviewTask = Task { [weak self, finishedUpdate] in
                await finishedUpdate?.value
                guard !Task.isCancelled else { return }
                guard let until = await self?.beginReview(id: id) else { return }
                let deadline = Task { [weak self] in
                    try await Task.sleep(until: until, clock: .continuous)
                    await self?.expireReview(id: id)
                }
                let decision = await receiving.onBatchOffer(total)
                deadline.cancel()
                guard !Task.isCancelled else { return }
                do {
                    try await self?.answerOffer(id: id, total: total, decision: decision, receiving: receiving)
                } catch {
                    await self?.disconnect()
                }
            }

        case .finishBatch(let id, let failed):
            guard case .receiving(var update) = batch else { throw LANError.invalidMessage }
            try update.finish(failed: failed)
            try await releaseBatch(reply: .batchFinished(id: id))
            // The completion callback may immediately offer a return batch. Its replies need the reader.
            finishedUpdate = Task { await receiving.onBatchUpdate(update) }

        case .probe, .commit:
            guard case .receiving(var update) = batch, update.pending > 0 else { throw LANError.invalidMessage }
            let outcome = try await receiving.receiveItem(message, bodyReceipts: bodyReceipts)
            if update.record(outcome) {
                batch = .receiving(update)
                await receiving.onBatchUpdate(update)
            }
            if case .presence(_, .missing) = outcome {
                await receiving.onPhotoProgress?(.waitingForOriginal)
            } else {
                await receiving.onPhotoProgress?(nil)
            }
            try await wire.send(outcome)

        default:
            try deliverReply(message)
        }
    }

    private func beginReview(id: UUID) -> ContinuousClock.Instant? {
        guard !disconnected, case .reviewing(id) = batch else { return nil }
        let until = ContinuousClock.now.advanced(by: LANWire.batchReviewTimeout)
        reviewDeadline = until
        return until
    }

    private func expireReview(id: UUID) {
        guard !disconnected, case .reviewing(id) = batch else { return }
        reviewExpired = true
        disconnect()
    }

    private func answerOffer(id: UUID, total: Int, decision: LANBatchDecision, receiving: LANReceivingSession) async throws {
        guard !disconnected, case .reviewing(id) = batch else { return }
        guard let reviewDeadline, ContinuousClock.now < reviewDeadline else {
            expireReview(id: id)
            return
        }
        self.reviewDeadline = nil
        switch decision {
        case .accept:
            let update = LANBatchUpdate(total: total)
            await receiving.onBatchUpdate(update)
            try Task.checkCancellation()
            batch = .receiving(update)
            try await wire.send(.batchDecision(id: id, accepted: true))
        case .decline:
            try await releaseBatch(reply: .batchDecision(id: id, accepted: false))
        case .busy:
            try await releaseBatch(reply: .batchBusy(id: id))
        }
    }

    /// A local offer made just as a batch ends must follow the previous decision/ack on the wire.
    private func releaseBatch(reply: LANMessage) async throws {
        let send = Task { [wire] in try await wire.send(reply) }
        lastClosingResponse = send
        batch = .idle
        try await send.value
    }

    private func deliverReply(_ message: LANMessage) throws {
        guard var pending = pendingRequest, pending.delivered < pending.ids.count else {
            throw LANError.invalidMessage
        }
        let id: UUID
        if case .bodyReceived(let reply, let offset) = message {
            guard case .commit = pending.kind, case .sending = batch,
                  pending.ids[pending.delivered] == reply, pending.expectedBodyOffset == offset else {
                throw LANError.invalidMessage
            }
            pendingRequest?.expectedBodyOffset = nil
            guard case .enqueued = pending.response.continuation.yield(message) else { throw LANError.invalidMessage }
            return
        }
        if case .commit = pending.kind {
            guard pending.delivered < pending.bodiesSent else { throw LANError.invalidMessage }
        }
        switch (message, pending.kind, batch) {
        case (.batchDecision(let reply, let accepted), .offer(let count), .offering):
            id = reply
            batch = accepted ? .sending(LANBatchUpdate(total: count)) : .idle
        case (.batchBusy(let reply), .offer, .offering), (.batchFinished(let reply), .finish, .sending):
            id = reply
            batch = .idle
        case (.presence(let reply, _), .probe, .sending(var update)),
             (.committed(let reply, _), .commit, .sending(var update)),
             (.itemError(let reply, _), .probe, .sending(var update)),
             (.itemError(let reply, _), .commit, .sending(var update)):
            id = reply
            _ = update.record(message)
            batch = .sending(update)
        default:
            throw LANError.invalidMessage
        }
        guard id == pending.ids[pending.delivered] else { throw LANError.invalidMessage }
        pending.delivered += 1
        if case .probe = pending.kind {
            switch message {
            case .presence(_, let result): pending.probeReplies.append(.success(result))
            case .itemError(_, let failure): pending.probeReplies.append(.failure(failure.receiverError(webSocket: wire.webSocket)))
            default: break
            }
        }
        if case .commit = pending.kind {
            switch message {
            case .committed(_, let result):
                guard pending.sourceFailures[id] == nil else { throw LANError.invalidMessage }
                pending.commitReplies.append(.success(result))
            case .itemError(_, let failure):
                pending.commitReplies.append(.failure(pending.sourceFailures[id] ?? failure.receiverError(webSocket: wire.webSocket)))
            default: throw LANError.invalidMessage
            }
        }
        pendingRequest = pending
        guard case .enqueued = pending.response.continuation.yield(message) else { throw LANError.invalidMessage }
        if pending.delivered == pending.ids.count { pending.response.continuation.finish() }
    }

    private func reply(timeout: Duration = LANWire.timeout) async throws -> LANMessage {
        guard let replies = pendingRequest?.response.stream else { throw BackupError.disconnected }
        return try await before(timeout) {
            var iterator = replies.makeAsyncIterator()
            guard let message = await iterator.next() else { throw BackupError.disconnected }
            return message
        }
    }

    /// Offers a positive number of photos. A decline returns false. Competing offers throw
    /// `LANError.sessionBusy`. In both cases either peer can offer a new batch on the same session.
    public func beginBatch(count: Int) async throws -> Bool {
        guard count > 0 else { throw LANError.invalidBatch }
        try await lastClosingResponse?.value
        return try await request(.offer(count: count)) { id in
            try await wire.send(.offerBatch(id: id, total: count))
            switch try await reply(timeout: LANWire.batchReplyTimeout) {
            case .batchDecision(let reply, let accepted) where reply == id: return accepted
            case .batchBusy(let reply) where reply == id: throw LANError.sessionBusy
            default: throw LANError.invalidMessage
            }
        }
    }

    /// Reports all item failures, including those that occurred before an item reached the receiver.
    public func finishBatch(failed: Int) async throws {
        try await request(.finish(failed: failed)) { id in
            try await wire.send(.finishBatch(id: id, failed: failed))
            guard case .batchFinished(let reply) = try await reply(), reply == id else {
                throw LANError.invalidMessage
            }
        }
    }

    public func probe(_ photo: PhotoDescriptor) async throws -> PhotoPresence {
        guard photo.isValid else { throw BackupError.invalidDescriptor }
        return try await request(.probe) { id in
            try await wire.send(.probe(id: id, photo: photo))
            switch try await reply() {
            case .presence(let reply, let result) where reply == id: return result
            case .itemError(let reply, let failure) where reply == id: throw failure.receiverError(webSocket: wire.webSocket)
            default: throw LANError.invalidMessage
            }
        }
    }

    package func probeTogether(_ photos: [PhotoDescriptor]) async throws -> PhotoProbeResults {
        guard (1...photoProbeGroupLimit).contains(photos.count),
              photos.allSatisfy(\.isValid) else { throw BackupError.invalidDescriptor }
        var results: [Result<PhotoPresence, BackupError>] = []
        do {
            try await request(.probe, count: photos.count) { pending in
                defer { results = pendingRequest?.probeReplies ?? [] }
                let frames = zip(pending.ids, photos).map { LANMessage.probe(id: $0, photo: $1) }
                try await wire.send(probes: frames)
                for _ in photos { _ = try await reply() }
            }
        } catch where error is CancellationError || (error as? BackupError) == .disconnected {
            return PhotoProbeResults(replies: results, interrupted: true)
        }
        return PhotoProbeResults(replies: results)
    }

    public func commit(_ photo: PhotoDescriptor, body: any PhotoBody) async throws -> PhotoCommit {
        try await commit(photo, body: body, onPhotoProgress: nil)
    }

    public func commit(
        _ photo: PhotoDescriptor, body: any PhotoBody, onPhotoProgress: PhotoProgressObserver?
    ) async throws -> PhotoCommit {
        guard photo.isValid else { throw BackupError.invalidDescriptor }
        return try await request(.commit) { id in
            try await sendPhoto(photo, body: body, id: id, onPhotoProgress: onPhotoProgress)
            _ = try await reply()
            guard let outcome = pendingRequest?.commitReplies.first else { throw LANError.invalidMessage }
            return try outcome.get()
        }
    }

    package func commitTogether(_ uploads: [PhotoUpload], onPhotoProgress: PhotoProgressObserver?) async
        -> [Result<PhotoCommit, BackupError>] {
        guard uploads.count > 1, uploads.count <= commitWindow,
              uploads.allSatisfy({ $0.descriptor.isValid && $0.descriptor.byteCount <= smallPhotoLimit }) else { return [] }
        var verified: [Result<PhotoCommit, BackupError>] = []
        do {
            try await request(.commit, count: uploads.count) { pending in
                defer { verified = pendingRequest?.commitReplies ?? [] }
                for (id, upload) in zip(pending.ids, uploads) {
                    try Task.checkCancellation()
                    try await sendPhoto(upload.descriptor, body: upload.body, id: id, onPhotoProgress: onPhotoProgress)
                }
                for _ in uploads { _ = try await reply() }
            }
        } catch {
            // The reader may have validated receipts before the next write or wait failed.
            disconnect()
        }
        return verified
    }

    private func sendPhoto(
        _ photo: PhotoDescriptor, body: any PhotoBody, id: UUID, onPhotoProgress: PhotoProgressObserver?
    ) async throws {
        try await wire.send(.commit(id: id, photo: photo))
        await onPhotoProgress?(.transferring(bytes: 0, totalBytes: photo.byteCount))
        let failure = try await sendBody(body, length: photo.byteCount, onPhotoProgress: onPhotoProgress)
        pendingRequest?.bodiesSent += 1
        if let failure {
            pendingRequest?.sourceFailures[id] = failure
            try await wire.send(.abortBody(id: id))
        } else {
            try await wire.send(.endBody(id: id))
            await onPhotoProgress?(.finalizing(totalBytes: photo.byteCount))
        }
    }

    private func sendBody(_ body: any PhotoBody, length: Int64, onPhotoProgress: PhotoProgressObserver?) async throws -> BackupError? {
        var remaining = length
        var progress = PhotoByteProgress()
        var chunks: [Data] = []
        var sentFirstChunk = false
        while true {
            let room = LANWire.bodyWindow - Int((length - remaining) % Int64(LANWire.bodyWindow))
            let limit = bodyReceipts ? min(room, photoChunkSize) : photoChunkSize
            let chunk: Data?
            var failure: BackupError?
            do {
                try Task.checkCancellation()
                chunk = try await body.read(maxBytes: limit)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                chunk = nil
                failure = error as? BackupError ?? .sourceUnavailable
            }

            if let chunk {
                if !chunk.isEmpty, chunk.count <= limit, Int64(chunk.count) <= remaining {
                    chunks.append(chunk)
                    remaining -= Int64(chunk.count)
                    if sentFirstChunk, chunks.count < LANWire.photoFramesPerWrite, remaining > 0,
                       !bodyReceipts || chunk.count < room { continue }
                } else {
                    failure = .integrity
                }
            } else if remaining > 0, failure == nil {
                failure = .integrity
            }

            if !chunks.isEmpty {
                // Keep validated bytes ahead of the end or abort marker.
                let offset = length - remaining
                let waitForReceipt = bodyReceipts && remaining > 0 && offset % Int64(LANWire.bodyWindow) == 0
                // Register before yielding to the network. A receipt may arrive before send returns.
                if waitForReceipt { pendingRequest?.expectedBodyOffset = offset }
                try await wire.send(photoChunks: chunks)
                if waitForReceipt {
                    guard case .bodyReceived = try await reply() else { throw LANError.invalidMessage }
                }
                sentFirstChunk = true
                chunks.removeAll(keepingCapacity: true)
                if let onPhotoProgress, let update = progress.report(bytes: length - remaining, totalBytes: length) {
                    await onPhotoProgress(update)
                }
            }
            if failure != nil || chunk == nil { return failure }
        }
    }

    private func request<T>(_ kind: Request, _ work: (UUID) async throws -> T) async throws -> T {
        try await request(kind, count: 1) { pending in try await work(pending.ids[0]) }
    }

    private func request<T>(_ kind: Request, count: Int, _ work: (PendingRequest) async throws -> T) async throws -> T {
        guard !disconnected, active else { throw BackupError.disconnected }
        switch kind {
        case .offer:
            guard case .idle = batch else { throw LANError.sessionBusy }
        case .finish(let failed):
            guard case .sending(let update) = batch, update.canFinish(failed: failed) else { throw LANError.invalidBatch }
        case .probe, .commit:
            guard case .sending(let outgoingBatch) = batch else { throw LANError.batchApprovalRequired }
            guard outgoingBatch.pending >= count else { throw LANError.invalidBatch }
        }
        guard pendingRequest == nil else { throw LANError.sessionBusy }
        let pending = PendingRequest(kind: kind, count: count)
        pendingRequest = pending
        if case .offer = kind { batch = .offering }
        defer { pendingRequest = nil }
        do {
            return try await withTaskCancellationHandler {
                try await work(pending)
            } onCancel: { [wire] in
                wire.cancel()
            }
        } catch is CancellationError {
            disconnect()
            throw CancellationError()
        } catch LANError.sessionBusy {
            throw LANError.sessionBusy
        } catch let issue as BackupError where issue != .disconnected {
            throw issue
        } catch {
            disconnect()
            throw BackupError.disconnected
        }
    }
}
