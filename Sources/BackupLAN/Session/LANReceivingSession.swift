import BackupCore
import Foundation
import os

struct LANReceivingSession: Sendable {
    let wire: LANWire
    let receiver: any BackupReceiver
    let onBatchOffer: @Sendable (Int) async -> Bool
    let onBatchUpdate: @Sendable (LANBatchUpdate) async -> Void

    func run(startingWith first: LANMessage) async throws {
        var request = first
        var batch: LANBatchUpdate?
        while true {
            let outcome: LANMessage
            let hasApprovedPhotoSlot = (batch?.pending ?? 0) > 0
            switch request {
            case .offerBatch(let id, let total):
                guard batch == nil, total > 0 else { throw LANError.invalidMessage }
                let (accepted, nextRequest) = try await reviewBatch(total: total)
                if accepted {
                    let update = LANBatchUpdate(total: total)
                    batch = update
                    await onBatchUpdate(update)
                }
                try await wire.send(.batchDecision(id: id, accepted: accepted))
                request = try await nextRequest.value
                continue

            case .finishBatch(let id, let failed):
                guard var update = batch else { throw LANError.invalidMessage }
                try update.finish(failed: failed)
                batch = nil
                await onBatchUpdate(update)
                outcome = .batchFinished(id: id)

            case .probe(let id, let photo):
                guard hasApprovedPhotoSlot else { throw LANError.invalidMessage }
                outcome = try await receiveProbe(id: id, photo: photo)

            case .commit(let id, let photo):
                guard hasApprovedPhotoSlot else { throw LANError.invalidMessage }
                outcome = try await receiveCommit(id: id, photo: photo)

            default:
                throw LANError.invalidMessage
            }
            if var update = batch, update.record(outcome) {
                batch = update
                await onBatchUpdate(update)
            }
            try await wire.send(outcome)
            request = try await wire.receiveControl()
        }
    }

    private func receiveProbe(id: UUID, photo: PhotoDescriptor) async throws -> LANMessage {
        do {
            guard photo.isValid else { throw BackupError.invalidDescriptor }
            return .presence(id: id, result: try await receiver.probe(photo))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .itemError(id: id, failure: LANItemFailure(error))
        }
    }

    private func receiveCommit(id: UUID, photo: PhotoDescriptor) async throws -> LANMessage {
        // An invalid length cannot establish a trustworthy frame boundary.
        guard photo.byteCount > 0 else { throw LANError.invalidMessage }
        let body = IncomingLANBody(wire: wire, id: id, length: photo.byteCount)
        var outcome: LANMessage
        do {
            guard photo.isValid else { throw BackupError.invalidDescriptor }
            let result = try await receiver.commit(photo, body: body)
            guard await body.completed else { throw BackupError.integrity }
            outcome = .committed(id: id, result: result)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            outcome = .itemError(id: id, failure: LANItemFailure(error))
        }
        // A storage failure may stop reading early. Consume the rest before the next request.
        do {
            try await body.finish()
        } catch BackupError.sourceUnavailable {
            outcome = .itemError(id: id, failure: LANItemFailure(BackupError.sourceUnavailable))
        }
        try Task.checkCancellation()
        return outcome
    }

    private func reviewBatch(total: Int) async throws -> (accepted: Bool, nextRequest: Task<LANMessage, any Error>) {
        let (decisions, channel) = AsyncThrowingStream<Bool, any Error>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let decisionMade = OSAllocatedUnfairLock(initialState: false)
        // Keep a read outstanding during review so a disconnect cancels the local prompt.
        let nextRequest = Task {
            do {
                let request = try await wire.receiveControl()
                guard decisionMade.withLock({ $0 }) else { throw LANError.invalidMessage }
                return request
            } catch {
                channel.finish(throwing: error)
                throw error
            }
        }
        let review = Task {
            let accepted = await onBatchOffer(total)
            guard !Task.isCancelled else { return }
            decisionMade.withLock { $0 = true }
            channel.yield(accepted)
            channel.finish()
        }
        defer { review.cancel() }
        do {
            let accepted = try await before(LANWire.batchReviewTimeout) {
                var iterator = decisions.makeAsyncIterator()
                guard let accepted = try await iterator.next() else { throw CancellationError() }
                return accepted
            }
            return (accepted, nextRequest)
        } catch {
            nextRequest.cancel()
            throw error
        }
    }
}
