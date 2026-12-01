import BackupCore
import CryptoKit
import Foundation

public struct BackupRecord: Identifiable, Sendable {
    public let photo: PhotoDescriptor
    public let fileURL: URL
    public var id: String { photo.digest }
}

public struct BackupInventory: Sendable {
    public let records: [BackupRecord]
    public let unreadableCount: Int
}

public actor FileBackupRepository: BackupReceiver {
    public nonisolated let root: URL
    private let layout: BackupLibraryLayout

    /// Opens or creates a version-one backup library within the caller's authorized folder.
    public init(root: URL) throws {
        self.root = root
        self.layout = try BackupLibraryLayout(root: root)
        try layout.prepare()
    }

    /// Verifies the committed original before reporting it as already backed up.
    public func probe(_ photo: PhotoDescriptor) async throws -> PhotoPresence {
        guard photo.isValid else { throw BackupError.invalidDescriptor }
        try layout.checkRoot()
        let folder = layout.directory(for: photo.digest)
        guard FileManager.default.fileExists(atPath: folder.path) else { return .missing }
        let existing = try layout.record(in: folder)
        guard existing.photo.byteCount == photo.byteCount else { throw BackupError.corruptBackup }
        let handle = try FileHandle(forReadingFrom: existing.fileURL)
        defer { try? handle.close() }

        var count: Int64 = 0
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: photoChunkSize), !chunk.isEmpty {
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
            return .stored
        }
        guard try await probe(photo) == .alreadyPresent else { throw BackupError.corruptBackup }
        return .alreadyPresent
    }

    /// Lists published photos and counts records that cannot be read.
    public func list() throws -> BackupInventory {
        var records: [BackupRecord] = []
        var unreadable = 0
        for folder in try layout.publishedDirectories() {
            do { records.append(try layout.record(in: folder)) }
            catch { unreadable += 1 }
        }
        records.sort {
            let order = $0.photo.displayName.localizedStandardCompare($1.photo.displayName)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        return BackupInventory(records: records, unreadableCount: unreadable)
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
