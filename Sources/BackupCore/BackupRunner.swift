import CryptoKit
import Foundation

public struct BackupRunner: Sendable {
    public init() {}

    /// Runs items in selection order. Reports the initial state and each result or interruption.
    public func run(
        items: [SourceItemID],
        source: any PhotoSource,
        receiver: any BackupReceiver,
        onProgress: @Sendable (BackupProgress) async -> Void = { _ in }
    ) async -> BackupProgress {
        await run(items: items, source: source, receiver: receiver, onPhotoProgress: nil, onProgress: onProgress)
    }

    /// Reports photo stages separately from confirmed batch counts.
    public func run(
        items: [SourceItemID],
        source: any PhotoSource,
        receiver: any BackupReceiver,
        onPhotoProgress: PhotoProgressObserver?,
        onProgress: @Sendable (BackupProgress) async -> Void = { _ in }
    ) async -> BackupProgress {
        var progress = BackupProgress(total: items.count)
        await onProgress(progress)
        for item in items {
            do {
                try Task.checkCancellation()
                await onPhotoProgress?(.preparing)
                let snapshot = try await source.prepare(item)
                defer { snapshot.discard() }
                let result = try await backup(snapshot, to: receiver, onPhotoProgress: onPhotoProgress)
                switch result {
                case .stored: progress.stored += 1
                case .alreadyPresent: progress.skipped += 1
                }
            } catch {
                if Task.isCancelled || error is CancellationError || (error as? BackupError) == .disconnected {
                    progress.interrupted = true
                } else {
                    let message = (error as? BackupError)?.errorDescription ?? "无法备份此照片，请重试。"
                    progress.recordFailure(message)
                }
            }
            await onProgress(progress)
            await onPhotoProgress?(nil)
            if progress.interrupted { break }
        }
        return progress
    }

    private func backup(
        _ snapshot: PreparedPhoto, to receiver: any BackupReceiver, onPhotoProgress: PhotoProgressObserver?
    ) async throws -> PhotoCommit {
        try Task.checkCancellation()
        await onPhotoProgress?(.hashing)
        let hashReader = try snapshot.open()
        let digest: String
        do {
            var hash = SHA256()
            var remaining = snapshot.byteCount
            while true {
                try Task.checkCancellation()
                guard let chunk = try await hashReader.read(maxBytes: photoChunkSize) else { break }
                guard !chunk.isEmpty, chunk.count <= photoChunkSize, Int64(chunk.count) <= remaining else {
                    throw BackupError.sourceUnavailable
                }
                remaining -= Int64(chunk.count)
                hash.update(data: chunk)
            }
            guard remaining == 0 else { throw BackupError.sourceUnavailable }
            digest = sha256Hex(hash.finalize())
        } catch {
            await hashReader.close()
            throw error
        }
        await hashReader.close()
        let photo = PhotoDescriptor(
            digest: digest, byteCount: snapshot.byteCount, displayName: snapshot.displayName
        )
        try Task.checkCancellation()
        await onPhotoProgress?(.checkingExisting)
        if try await receiver.probe(photo) == .alreadyPresent { return .alreadyPresent }

        try Task.checkCancellation()
        let body = try snapshot.open()
        do {
            try Task.checkCancellation()
            let result = try await receiver.commit(photo, body: body, onPhotoProgress: onPhotoProgress)
            await body.close()
            return result
        } catch {
            await body.close()
            throw error
        }
    }
}
