import BackupCore
import Foundation

actor IncomingLANBody: PhotoBody {
    private enum End { case complete, aborted }
    private let wire: LANWire
    private let id: UUID
    private let length: Int64
    private let bodyReceipts: Bool
    private let onPhotoProgress: PhotoProgressObserver?
    private var progress = PhotoByteProgress()
    private var remaining: Int64
    private var pending = Data()
    private var end: End?
    private var failure: (any Error)?
    private var closed = false

    init(wire: LANWire, id: UUID, length: Int64, bodyReceipts: Bool, onPhotoProgress: PhotoProgressObserver? = nil) {
        self.wire = wire
        self.id = id
        self.length = length
        self.bodyReceipts = bodyReceipts
        self.onPhotoProgress = onPhotoProgress
        remaining = length
    }

    var completed: Bool { end == .complete }

    func read(maxBytes: Int) async throws -> Data? {
        guard !closed, maxBytes > 0 else { throw BackupError.integrity }
        return try await next(maxBytes: maxBytes, onPhotoProgress: onPhotoProgress)
    }

    func close() { closed = true }

    func finish() async throws {
        while try await next(maxBytes: photoChunkSize, onPhotoProgress: nil) != nil {}
    }

    private func next(maxBytes: Int, onPhotoProgress: PhotoProgressObserver?) async throws -> Data? {
        if let failure { throw failure }
        switch end {
        case .complete: return nil
        case .aborted: throw BackupError.sourceUnavailable
        case nil: break
        }
        if pending.isEmpty {
            do {
                let offset = length - remaining
                let used = Int(offset % Int64(LANWire.bodyWindow))
                // The previous frame is fully consumed. Draining after a storage error follows the same path.
                if bodyReceipts, offset > 0, remaining > 0, used == 0 {
                    try await wire.send(.bodyReceived(id: id, offset: offset))
                }
                switch try await wire.receive(headerTimeout: LANWire.timeout) {
                case .bytes(let bytes) where Int64(bytes.count) <= remaining:
                    guard !bodyReceipts || bytes.count <= LANWire.bodyWindow - used else {
                        throw LANError.invalidMessage
                    }
                    remaining -= Int64(bytes.count)
                    pending = bytes
                    if let onPhotoProgress, let update = progress.report(bytes: length - remaining, totalBytes: length) {
                        await onPhotoProgress(update)
                    }
                case .control(.endBody(let reply)) where reply == id && remaining == 0:
                    end = .complete
                    await onPhotoProgress?(.finalizing(totalBytes: length))
                    return nil
                case .control(.abortBody(let reply)) where reply == id:
                    end = .aborted
                    throw BackupError.sourceUnavailable
                default:
                    throw LANError.invalidMessage
                }
            } catch {
                failure = error
                throw error
            }
        }
        let count = min(maxBytes, pending.count)
        let result = Data(pending.prefix(count))
        pending.removeFirst(count)
        return result
    }
}
