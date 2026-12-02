import CryptoKit
import Foundation

public struct BackupRunner: Sendable {
    public init() {}

    /// Shares lazily prepared snapshots and digests among the recipients of one outgoing batch.
    /// The owner closes it once all recipient runs have ended.
    public actor SharedSelection {
        private struct CachedPhoto {
            let preparation: Task<ReadyPhoto, Error>
            var recipients: Set<UUID>
        }

        private let source: any PhotoSource
        private var recipients: Set<UUID>
        private var photos: [Int: CachedPhoto] = [:]

        /// Recipient identifiers remain stable until their send attempt completes or is withdrawn.
        public init(source: any PhotoSource, recipients: Set<UUID>) {
            self.source = source
            self.recipients = recipients
        }

        fileprivate func photo(
            _ item: SourceItemID, at index: Int, recipient: UUID, onPhotoProgress: PhotoProgressObserver?
        ) async throws -> ReadyPhoto {
            guard recipients.contains(recipient) else { throw CancellationError() }
            if let previous = photos[index] { return try await previous.preparation.value }
            let preparation = Task { [source] in
                try await BackupRunner().prepare(item, from: source, onPhotoProgress: onPhotoProgress)
            }
            photos[index] = CachedPhoto(preparation: preparation, recipients: recipients)
            return try await preparation.value
        }

        fileprivate func finished(_ index: Int, recipient: UUID) {
            guard var photo = photos[index], photo.recipients.remove(recipient) != nil else { return }
            if photo.recipients.isEmpty {
                photos.removeValue(forKey: index)
                photo.preparation.cancel()
            } else {
                photos[index] = photo
            }
        }

        /// Releases snapshots a finished or disconnected recipient will no longer read.
        public func withdraw(_ recipient: UUID) {
            guard recipients.remove(recipient) != nil else { return }
            for index in Array(photos.keys) { finished(index, recipient: recipient) }
        }

        /// Cancels outstanding preparations and releases cached snapshots as readers finish.
        public func close() {
            recipients.removeAll()
            for photo in photos.values { photo.preparation.cancel() }
            photos.removeAll()
        }
    }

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
        await run(items: items, receiver: receiver, onPhotoProgress: onPhotoProgress, onProgress: onProgress) { _, item in
            try await prepare(item, from: source, onPhotoProgress: onPhotoProgress)
        }
    }

    /// Runs one recipient with the snapshots shared by an outgoing batch. Each upload opens its own reader.
    public func run(
        items: [SourceItemID],
        selection: SharedSelection,
        recipient: UUID,
        receiver: any BackupReceiver,
        onPhotoProgress: PhotoProgressObserver?,
        onProgress: @Sendable (BackupProgress) async -> Void = { _ in }
    ) async -> BackupProgress {
        await run(items: items, receiver: receiver, onPhotoProgress: onPhotoProgress, onProgress: onProgress,
                  onItemFinished: { await selection.finished($0, recipient: recipient) }) { index, item in
            try await selection.photo(item, at: index, recipient: recipient, onPhotoProgress: onPhotoProgress)
        }
    }

    private func run(
        items: [SourceItemID],
        receiver: any BackupReceiver,
        onPhotoProgress: PhotoProgressObserver?,
        onProgress: @Sendable (BackupProgress) async -> Void,
        onItemFinished: (Int) async -> Void = { _ in },
        prepare: (Int, SourceItemID) async throws -> ReadyPhoto
    ) async -> BackupProgress {
        var progress = BackupProgress(total: items.count)
        await onProgress(progress)
        for (index, item) in items.enumerated() {
            do {
                try Task.checkCancellation()
                await onPhotoProgress?(.preparing)
                let photo = try await prepare(index, item)
                let result = try await backup(photo, to: receiver, onPhotoProgress: onPhotoProgress)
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
            await onItemFinished(index)
            await onProgress(progress)
            await onPhotoProgress?(nil)
            if progress.interrupted { break }
        }
        return progress
    }

    private func prepare(
        _ item: SourceItemID, from source: any PhotoSource, onPhotoProgress: PhotoProgressObserver?
    ) async throws -> ReadyPhoto {
        let snapshot = try await source.prepare(item)
        do {
            return ReadyPhoto(snapshot: snapshot, digest: try await digest(snapshot, onPhotoProgress: onPhotoProgress))
        } catch {
            snapshot.discard()
            throw error
        }
    }

    private func digest(_ snapshot: PreparedPhoto, onPhotoProgress: PhotoProgressObserver?) async throws -> String {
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
        return digest
    }

    private func backup(
        _ ready: ReadyPhoto, to receiver: any BackupReceiver, onPhotoProgress: PhotoProgressObserver?
    ) async throws -> PhotoCommit {
        try Task.checkCancellation()
        let photo = ready.descriptor
        await onPhotoProgress?(.checkingExisting)
        if try await receiver.probe(photo) == .alreadyPresent { return .alreadyPresent }

        try Task.checkCancellation()
        let body = try ready.snapshot.open()
        defer { withExtendedLifetime(ready) {} }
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

private final class ReadyPhoto: Sendable {
    let snapshot: PreparedPhoto
    let descriptor: PhotoDescriptor

    init(snapshot: PreparedPhoto, digest: String) {
        self.snapshot = snapshot
        descriptor = PhotoDescriptor(digest: digest, byteCount: snapshot.byteCount, displayName: snapshot.displayName)
    }

    deinit { snapshot.discard() }
}
