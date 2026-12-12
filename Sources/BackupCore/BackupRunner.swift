import CryptoKit
import Foundation
import os

public struct BackupRunner: Sendable {
    private static let preparationBudget: Int64 = 8 * 1024 * 1024
    private typealias Preparation = @Sendable (Int, SourceItemID, PhotoProgressObserver?) async throws -> ReadyPhoto

    private struct PreparedItem: Sendable {
        let index: Int
        var result: Result<ReadyPhoto, any Error>?
    }

    public init() {}

    /// Retain alongside the original selection across attempts. Contains no file handles or snapshots.
    public final class SelectionIdentity: Sendable {
        private let descriptors = OSAllocatedUnfairLock(initialState: [Int: PhotoDescriptor]())

        public init() {}

        /// Unread entries have no bytes to compare when the user retries a declined offer.
        public var preparedCount: Int { descriptors.withLock { $0.count } }

        fileprivate func confirm(_ photo: PhotoDescriptor, at index: Int) throws {
            try Task.checkCancellation()
            try descriptors.withLock { known in
                if let original = known[index] {
                    guard photo.digest == original.digest, photo.byteCount == original.byteCount else {
                        throw BackupError.rejected("原件已变化，请重新选择照片。")
                    }
                } else {
                    known[index] = photo
                }
            }
        }
    }

    /// Shares a snapshot while at least one recipient is preparing or reading it.
    /// Later recipients can prepare the original again. The owner closes the selection when the batch ends.
    public actor SharedSelection {
        private struct CachedPhoto {
            let preparation: Task<ReadyPhoto, Error>
            var readers: Set<UUID>
        }

        private let source: any PhotoSource
        private var recipients: Set<UUID>
        private var photos: [Int: CachedPhoto] = [:]
        private let identity: SelectionIdentity

        /// Recipient identifiers remain stable until their send attempt completes or is withdrawn.
        public init(source: any PhotoSource, recipients: Set<UUID>, identity: SelectionIdentity = SelectionIdentity()) {
            self.identity = identity
            self.source = source
            self.recipients = recipients
        }

        fileprivate func photo(
            _ item: SourceItemID, at index: Int, recipient: UUID, onPhotoProgress: PhotoProgressObserver?
        ) async throws -> ReadyPhoto {
            try Task.checkCancellation()
            guard recipients.contains(recipient) else { throw CancellationError() }
            let preparation: Task<ReadyPhoto, Error>
            if var previous = photos[index] {
                previous.readers.insert(recipient)
                photos[index] = previous
                preparation = previous.preparation
            } else {
                preparation = Task { [source, identity] in
                    let ready = try await BackupRunner().prepare(item, from: source, onPhotoProgress: onPhotoProgress)
                    try identity.confirm(ready.descriptor, at: index)
                    return ready
                }
                photos[index] = CachedPhoto(preparation: preparation, readers: [recipient])
            }
            return try await withTaskCancellationHandler {
                let ready = try await preparation.value
                try Task.checkCancellation()
                return ready
            } onCancel: {
                Task { await self.finished(index, recipient: recipient) }
            }
        }

        fileprivate func finished(_ index: Int, recipient: UUID) {
            guard var photo = photos[index], photo.readers.remove(recipient) != nil else { return }
            if photo.readers.isEmpty {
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
        await run(items: items, receiver: receiver, onPhotoProgress: onPhotoProgress, onProgress: onProgress) { _, item, observer in
            try await prepare(item, from: source, onPhotoProgress: observer)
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
        let progress = await run(items: items, receiver: receiver, onPhotoProgress: onPhotoProgress, onProgress: onProgress,
                                 onItemFinished: { await selection.finished($0, recipient: recipient) }) { index, item, observer in
            try await selection.photo(item, at: index, recipient: recipient, onPhotoProgress: observer)
        }
        await selection.withdraw(recipient)
        return progress
    }

    private func run(
        items: [SourceItemID],
        receiver: any BackupReceiver,
        onPhotoProgress: PhotoProgressObserver?,
        onProgress: @Sendable (BackupProgress) async -> Void,
        onItemFinished: (Int) async -> Void = { _ in },
        prepare: @escaping Preparation
    ) async -> BackupProgress {
        var progress = BackupProgress(total: items.count)
        await onProgress(progress)
        if items.count > 1, let receiver = receiver as? any BatchedPhotoProbeReceiver {
            return await runPipeline(items, receiver: receiver, progress: progress, onPhotoProgress: onPhotoProgress,
                                     onProgress: onProgress, onItemFinished: onItemFinished, prepare: prepare)
        }
        for (index, item) in items.enumerated() {
            do {
                try Task.checkCancellation()
                await onPhotoProgress?(.preparing)
                let photo = try await prepare(index, item, onPhotoProgress)
                let result = try await backup(photo, to: receiver, presence: nil, onPhotoProgress: onPhotoProgress)
                record(result, in: &progress)
            } catch {
                record(error, at: index, in: &progress)
            }
            await onItemFinished(index)
            await onProgress(progress)
            await onPhotoProgress?(nil)
            if progress.interrupted { break }
        }
        return progress
    }

    private func runPipeline(
        _ items: [SourceItemID],
        receiver: any BatchedPhotoProbeReceiver,
        progress initial: BackupProgress,
        onPhotoProgress: PhotoProgressObserver?,
        onProgress: @Sendable (BackupProgress) async -> Void,
        onItemFinished: (Int) async -> Void,
        prepare: @escaping Preparation
    ) async -> BackupProgress {
        await withTaskGroup(of: [PreparedItem].self) { preparation in
            defer { preparation.cancelAll() }
            var progress = initial
            await onPhotoProgress?(.preparing)
            var group = await prepareGroup(items, startingAt: 0, onPhotoProgress: onPhotoProgress, prepare: prepare)

            while let last = group.last, !Task.isCancelled {
                let nextIndex = last.index + 1
                if nextIndex < items.count {
                    preparation.addTask {
                        await prepareGroup(items, startingAt: nextIndex, onPhotoProgress: nil, prepare: prepare)
                    }
                }
                let lookups: (results: [Int: Result<PhotoPresence, BackupError>], interrupted: Bool)
                do {
                    await onPhotoProgress?(.checkingExisting)
                    lookups = try await probeGroup(group, receiver: receiver)
                } catch {
                    progress.interrupted = true
                    break
                }
                if lookups.interrupted { preparation.cancelAll() }
                // Count verified results before a later body upload can lose the connection.
                for position in group.indices {
                    let index = group[position].index
                    switch lookups.results[index] {
                    case .success(.alreadyPresent):
                        progress.skipped += 1
                    case .failure(let error):
                        progress.recordFailure(error.errorDescription ?? "无法备份此照片，请重试。", at: index)
                    case .success(.missing), nil:
                        continue
                    }
                    group[position].result = nil
                    await onItemFinished(index)
                    await onProgress(progress)
                }
                if lookups.interrupted {
                    progress.interrupted = true
                    break
                }

                // Mixed groups and repeated digests still require the per-photo checks below.
                if let commits = await commitGroupIfSupported(group, results: lookups.results,
                                                               receiver: receiver, onPhotoProgress: onPhotoProgress) {
                    for (position, reply) in commits.enumerated() {
                        let index = group[position].index
                        switch reply {
                        case .success(let result): record(result, in: &progress)
                        case .failure(let error):
                            progress.recordFailure(error.errorDescription ?? "无法备份此照片，请重试。", at: index)
                        }
                        group[position].result = nil
                        await onItemFinished(index)
                        await onProgress(progress)
                    }
                    if commits.count != group.count {
                        progress.interrupted = true
                        break
                    }
                }

                for position in group.indices {
                    guard let prepared = group[position].result else { continue }
                    let index = group[position].index
                    do {
                        try Task.checkCancellation()
                        let photo = try prepared.get()
                        let presence: PhotoPresence? = lookups.results[index] == nil ? nil : .missing
                        let result = try await backup(photo, to: receiver, presence: presence,
                                                      onPhotoProgress: onPhotoProgress)
                        record(result, in: &progress)
                    } catch {
                        record(error, at: index, in: &progress)
                    }
                    group[position].result = nil
                    await onItemFinished(index)
                    await onProgress(progress)
                    await onPhotoProgress?(nil)
                    if progress.interrupted {
                        preparation.cancelAll()
                        return progress
                    }
                }
                group.removeAll()
                await onPhotoProgress?(nil)
                guard nextIndex < items.count else { break }
                await onPhotoProgress?(.preparing)
                group = await preparation.next() ?? []
            }
            if progress.interrupted || Task.isCancelled {
                preparation.cancelAll()
                progress.interrupted = true
                await onProgress(progress)
                await onPhotoProgress?(nil)
            }
            return progress
        }
    }

    private func prepareGroup(
        _ items: [SourceItemID], startingAt start: Int, onPhotoProgress: PhotoProgressObserver?, prepare: Preparation
    ) async -> [PreparedItem] {
        var group: [PreparedItem] = []
        var remaining = Self.preparationBudget
        for index in start..<min(start + photoProbeGroupLimit, items.count) {
            if Task.isCancelled { break }
            do {
                let photo = try await prepare(index, items[index], index == start ? onPhotoProgress : nil)
                try Task.checkCancellation()
                guard photo.descriptor.isValid else { throw BackupError.invalidDescriptor }
                group.append(PreparedItem(index: index, result: .success(photo)))
                remaining -= min(remaining, photo.descriptor.byteCount)
                if remaining == 0 { break }
            } catch {
                group.append(PreparedItem(index: index, result: .failure(error)))
                if error is CancellationError || Task.isCancelled { break }
            }
        }
        return group
    }

    private func commitGroupIfSupported(
        _ group: [PreparedItem], results: [Int: Result<PhotoPresence, BackupError>],
        receiver: any BatchedPhotoProbeReceiver, onPhotoProgress: PhotoProgressObserver?
    ) async -> [Result<PhotoCommit, BackupError>]? {
        guard group.count > 1, let receiver = receiver as? any GroupedPhotoReceiver,
              group.allSatisfy({ item in
                  guard case .success(.missing) = results[item.index], case .success(let ready)? = item.result else { return false }
                  return ready.descriptor.byteCount <= smallPhotoLimit
              }), await receiver.commitWindow >= group.count else { return nil }

        var uploads: [PhotoUpload] = []
        do {
            for item in group {
                try Task.checkCancellation()
                guard let ready = try item.result?.get() else { throw BackupError.sourceUnavailable }
                uploads.append(PhotoUpload(descriptor: ready.descriptor, body: try ready.snapshot.open()))
            }
        } catch {
            for upload in uploads { await upload.body.close() }
            // No frames have been sent. Retry individually to isolate an unavailable original.
            return nil
        }
        let replies = await receiver.commitTogether(uploads, onPhotoProgress: onPhotoProgress)
        for upload in uploads { await upload.body.close() }
        return replies
    }

    private func probeGroup(
        _ group: [PreparedItem], receiver: any BatchedPhotoProbeReceiver
    ) async throws -> (results: [Int: Result<PhotoPresence, BackupError>], interrupted: Bool) {
        var digests: Set<String> = []
        var indices: [Int] = []
        var descriptors: [PhotoDescriptor] = []
        for item in group {
            guard case .success(let photo)? = item.result else { continue }
            // A repeated digest needs a fresh check after its first occurrence finishes.
            if digests.insert(photo.descriptor.digest).inserted {
                indices.append(item.index)
                descriptors.append(photo.descriptor)
            }
        }
        if descriptors.isEmpty { return ([:], false) }
        let lookup = try await receiver.probeTogether(descriptors)
        guard lookup.replies.count <= indices.count,
              lookup.interrupted || lookup.replies.count == indices.count else { throw BackupError.disconnected }
        return (Dictionary(uniqueKeysWithValues: zip(indices, lookup.replies)), lookup.interrupted)
    }

    private func record(_ result: PhotoCommit, in progress: inout BackupProgress) {
        switch result {
        case .stored: progress.stored += 1
        case .alreadyPresent: progress.skipped += 1
        }
    }

    private func record(_ error: any Error, at index: Int, in progress: inout BackupProgress) {
        if Task.isCancelled || error is CancellationError || (error as? BackupError) == .disconnected {
            progress.interrupted = true
        } else {
            let message = (error as? BackupError)?.errorDescription ?? "无法备份此照片，请重试。"
            progress.recordFailure(message, at: index)
        }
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
        _ ready: ReadyPhoto, to receiver: any BackupReceiver, presence: PhotoPresence?, onPhotoProgress: PhotoProgressObserver?
    ) async throws -> PhotoCommit {
        try Task.checkCancellation()
        let photo = ready.descriptor
        let known: PhotoPresence
        if let presence {
            known = presence
        } else {
            await onPhotoProgress?(.checkingExisting)
            known = try await receiver.probe(photo)
        }
        if known == .alreadyPresent { return .alreadyPresent }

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
