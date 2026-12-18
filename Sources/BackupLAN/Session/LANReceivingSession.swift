import BackupCore
import Foundation

struct LANReceivingSession: Sendable {
    let wire: LANWire
    let receiver: any BackupReceiver
    let onBatchOffer: @Sendable (Int) async -> LANBatchDecision
    let onPhotoProgress: PhotoProgressObserver?
    let onBatchUpdate: @Sendable (LANBatchUpdate) async -> Void

    func receiveItem(_ message: LANMessage, bodyReceipts: Bool) async throws -> LANMessage {
        switch message {
        case .probe(let id, let photo): return try await receiveProbe(id: id, photo: photo)
        case .commit(let id, let photo): return try await receiveCommit(id: id, photo: photo, bodyReceipts: bodyReceipts)
        default: throw LANError.invalidMessage
        }
    }

    private func receiveProbe(id: UUID, photo: PhotoDescriptor) async throws -> LANMessage {
        do {
            guard photo.isValid else { throw BackupError.invalidDescriptor }
            await onPhotoProgress?(.checkingExisting)
            return .presence(id: id, result: try await receiver.probe(photo))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .itemError(id: id, failure: LANItemFailure(error))
        }
    }

    private func receiveCommit(id: UUID, photo: PhotoDescriptor, bodyReceipts: Bool) async throws -> LANMessage {
        // An invalid length cannot establish a trustworthy frame boundary.
        guard photo.byteCount > 0 else { throw LANError.invalidMessage }
        let body = IncomingLANBody(wire: wire, id: id, length: photo.byteCount,
                                   bodyReceipts: bodyReceipts, onPhotoProgress: onPhotoProgress)
        var outcome: LANMessage
        do {
            guard photo.isValid else { throw BackupError.invalidDescriptor }
            await onPhotoProgress?(.transferring(bytes: 0, totalBytes: photo.byteCount))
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
}
