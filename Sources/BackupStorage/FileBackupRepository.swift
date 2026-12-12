import BackupCore
import CryptoKit
import Darwin
import Foundation
import os

/// File identity and change time, used only to invalidate in-memory display data.
public struct BackupFileRevision: Hashable, Sendable {
    private let device: dev_t
    private let inode: ino_t
    private let seconds: Int
    private let nanoseconds: Int
    private let size: off_t
    private let modifiedSeconds: Int
    private let modifiedNanoseconds: Int

    init(_ status: stat) {
        device = status.st_dev
        inode = status.st_ino
        seconds = status.st_ctimespec.tv_sec
        nanoseconds = status.st_ctimespec.tv_nsec
        size = status.st_size
        modifiedSeconds = status.st_mtimespec.tv_sec
        modifiedNanoseconds = status.st_mtimespec.tv_nsec
    }

    /// Other volumes can expose coarse or synthesized file identities and timestamps.
    public static func supportsCaching(at url: URL) -> Bool {
        var volume = statfs()
        guard statfs(url.path, &volume) == 0 else { return false }
        return withUnsafeBytes(of: &volume.f_fstypename) { $0.starts(with: "apfs\0".utf8) }
    }

    public init?(readableFile url: URL) {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { return nil }
        self.init(status)
    }
}

public struct BackupRecord: Identifiable, Sendable {
    public let photo: PhotoDescriptor
    public let fileURL: URL
    let metadataRevision: BackupFileRevision
    /// Changes when the original is replaced or modified between inventories.
    public let fileRevision: BackupFileRevision
    /// Reused only while the volume can establish that the displayed file is unchanged.
    public let thumbnailID: UUID
    public var id: String { photo.digest }
}

public struct BackupInventory: Sendable {
    public let records: [BackupRecord]
    public let unreadableCount: Int
}

public actor FileBackupRepository: BackupReceiver {
    public nonisolated let root: URL
    private let layout: BackupLibraryLayout
    private let inventory: InventoryReader

    /// Changes only for newly published originals in this process. External edits require an explicit list.
    public nonisolated var inventoryRevision: UInt64 { inventory.revision }

    /// Opens or creates a version-one backup library within the caller's authorized folder.
    public init(root: URL) throws {
        self.root = root
        self.layout = try BackupLibraryLayout(root: root)
        try layout.prepare()
        inventory = InventoryReader.shared(for: layout.identity)
    }

    /// Verifies the committed original before reporting it as already backed up.
    public func probe(_ photo: PhotoDescriptor) async throws -> PhotoPresence {
        guard photo.isValid else { throw BackupError.invalidDescriptor }
        let rootFD = try layout.openRoot()
        defer { close(rootFD) }
        var status = stat()
        if fstatat(rootFD, photo.digest, &status, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT { return .missing }
        let existing = try layout.record(for: photo.digest, in: rootFD)
        guard existing.photo.byteCount == photo.byteCount else { throw BackupError.corruptBackup }
        let handle = try FileHandle(forReadingFrom: existing.fileURL)
        defer { try? handle.close() }

        var count: Int64 = 0
        var hash = SHA256()
        while let chunk = try handle.readBlock(upToCount: photoChunkSize), !chunk.isEmpty {
            try Task.checkCancellation()
            guard Int64(chunk.count) <= photo.byteCount - count else { throw BackupError.corruptBackup }
            count += Int64(chunk.count)
            hash.update(data: chunk)
        }
        guard count == photo.byteCount, sha256Hex(hash.finalize()) == photo.digest else {
            throw BackupError.corruptBackup
        }
        do {
            guard try PhotoFileFormat.identify(existing.fileURL).rawValue == existing.fileURL.pathExtension else {
                throw BackupError.corruptBackup
            }
        } catch BackupError.unsupportedFormat {
            throw BackupError.corruptBackup
        }
        return .alreadyPresent
    }

    /// Publishes a complete photo without overwriting an existing copy.
    public func commit(_ photo: PhotoDescriptor, body: any PhotoBody) async throws -> PhotoCommit {
        guard photo.isValid else { throw BackupError.invalidDescriptor }
        let stage = try layout.makeStage()
        defer { stage.remove() }

        let payload = stage.directory.appendingPathComponent("payload")
        guard FileManager.default.createFile(atPath: payload.path, contents: nil) else {
            throw BackupError.storage("无法写入备份文件。请检查剩余空间和目录权限。")
        }
        try await writeValidated(photo, body: body, to: payload)
        try layout.finishStage(stage, payload: payload, photo: photo)
        try Task.checkCancellation()

        if try layout.publish(stage.directory, to: layout.directory(for: photo.digest)) {
            inventory.didPublish()
            return .stored
        }
        guard try await probe(photo) == .alreadyPresent else { throw BackupError.corruptBackup }
        return .alreadyPresent
    }

    /// Lists published photos and counts records that cannot be read.
    public nonisolated func list() async throws -> BackupInventory {
        try await inventory.read(layout, reusing: nil)
    }

    /// Shares a completed scan only for the requested in-process revision. Never used for deduplication.
    public nonisolated func list(reusing revision: UInt64) async throws -> BackupInventory {
        try await inventory.read(layout, reusing: revision)
    }

    private func writeValidated(_ photo: PhotoDescriptor, body: any PhotoBody, to destination: URL) async throws {
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        var count: Int64 = 0
        var hash = SHA256()
        while let chunk = try await body.read(maxBytes: photoChunkSize) {
            try Task.checkCancellation()
            guard !chunk.isEmpty, chunk.count <= photoChunkSize,
                  Int64(chunk.count) <= photo.byteCount - count else { throw BackupError.integrity }
            try handle.write(contentsOf: chunk)
            hash.update(data: chunk)
            count += Int64(chunk.count)
        }
        guard count == photo.byteCount, sha256Hex(hash.finalize()) == photo.digest else {
            throw BackupError.integrity
        }
        try handle.synchronize()
    }
}

// Scanning a large library must not occupy the actor that acknowledges incoming transfers.
private actor InventoryReader {
    private struct WeakReader: Sendable {
        weak var reader: InventoryReader?
    }

    private static let readers = OSAllocatedUnfairLock(initialState: [BackupLibraryLayout.Identity: WeakReader]())

    static func shared(for id: BackupLibraryLayout.Identity) -> InventoryReader {
        readers.withLock { readers in
            if let existing = readers[id]?.reader { return existing }
            readers = readers.filter { $0.value.reader != nil }
            let reader = InventoryReader()
            readers[id] = WeakReader(reader: reader)
            return reader
        }
    }

    private let generation = OSAllocatedUnfairLock(initialState: UInt64(0))
    nonisolated var revision: UInt64 { generation.withLock { $0 } }
    nonisolated func didPublish() { generation.withLock { $0 &+= 1 } }

    private var previous: [String: BackupRecord] = [:]
    private var last: (revision: UInt64, inventory: BackupInventory)?

    func read(_ layout: BackupLibraryLayout, reusing requested: UInt64?) throws -> BackupInventory {
        try Task.checkCancellation()
        let rootFD = try layout.openRoot()
        defer { close(rootFD) }
        let start = revision
        if requested == start, let last, last.revision == start { return last.inventory }
        last = nil
        var current: [String: BackupRecord] = [:]
        var unreadable = 0
        for name in try layout.entryNames() {
            try Task.checkCancellation()
            guard PhotoDescriptor.isDigest(name) else { continue }
            do {
                current[name] = try autoreleasepool {
                    try layout.record(for: name, in: rootFD, cached: previous[name])
                }
            } catch { unreadable += 1 }
        }
        try Task.checkCancellation()
        try layout.checkRoot()
        let records = current.values.sorted {
            let order = $0.photo.displayName.localizedStandardCompare($1.photo.displayName)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        try Task.checkCancellation()
        previous = current
        let result = BackupInventory(records: records, unreadableCount: unreadable)
        last = (start, result)
        return result
    }
}
