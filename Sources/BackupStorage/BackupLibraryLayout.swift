import BackupCore
import Darwin
import Foundation

struct BackupLibraryLayout: Sendable {
    let root: URL
    private static let stagingPrefix = ".pending-"
    private static let metadataLimit = 16 * 1024

    func prepare() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let marker = root.appendingPathComponent(".memolight-format")
        let version = Data("1\n".utf8)
        if !FileManager.default.fileExists(atPath: marker.path) {
            let stage = try makeStage()
            defer { stage.remove() }
            let proposedMarker = stage.directory.appendingPathComponent("format")
            try version.write(to: proposedMarker)
            _ = try publish(proposedMarker, to: marker)
        }
        let handle = try FileHandle(forReadingFrom: marker)
        defer { try? handle.close() }
        guard try handle.read(upToCount: version.count + 1) == version else {
            throw BackupError.incompatibleLibrary
        }
        removeAbandonedStages()
    }

    func directory(for digest: String) -> URL {
        root.appendingPathComponent(digest, isDirectory: true)
    }

    func makeStage() throws -> BackupStage {
        let folder = root.appendingPathComponent(Self.stagingPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        guard let lock = Self.lockStage(folder) else {
            try? FileManager.default.removeItem(at: folder)
            throw BackupError.storage("无法锁定备份临时文件夹。请检查目录权限。")
        }
        return BackupStage(directory: folder, lock: lock)
    }

    func finishStage(_ stage: BackupStage, payload: URL, photo: PhotoDescriptor) throws {
        let format = try PhotoFileFormat.identify(payload)
        let file = stage.directory.appendingPathComponent("photo.\(format.rawValue)")
        try FileManager.default.moveItem(at: payload, to: file)
        let entry = Metadata(photo: photo, fileExtension: format.rawValue)
        try JSONEncoder().encode(entry).write(to: stage.directory.appendingPathComponent("metadata.json"))
    }

    /// Publishes an item within this library without replacing an existing destination.
    func publish(_ staged: URL, to destination: URL) throws -> Bool {
        if renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return true }
        let failure = errno
        if failure == EEXIST { return false }
        throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
    }

    func publishedDirectories() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .filter { PhotoDescriptor.isDigest($0.lastPathComponent) }
    }

    func record(in directory: URL) throws -> BackupRecord {
        do {
            let folder = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard folder.isDirectory == true, folder.isSymbolicLink != true else { throw BackupError.corruptBackup }
            let metadata = directory.appendingPathComponent("metadata.json")
            let attributes = try metadata.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else { throw BackupError.corruptBackup }
            let handle = try FileHandle(forReadingFrom: metadata)
            defer { try? handle.close() }
            guard let bytes = try handle.read(upToCount: Self.metadataLimit + 1),
                  bytes.count <= Self.metadataLimit else { throw BackupError.corruptBackup }

            let entry = try JSONDecoder().decode(Metadata.self, from: bytes)
            guard entry.photo.isValid, entry.photo.digest == directory.lastPathComponent,
                  PhotoFileFormat(rawValue: entry.fileExtension) != nil else { throw BackupError.corruptBackup }
            let file = directory.appendingPathComponent("photo.\(entry.fileExtension)")
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, Int64(size) == entry.photo.byteCount else {
                throw BackupError.corruptBackup
            }
            return BackupRecord(photo: entry.photo, fileURL: file)
        } catch {
            throw BackupError.corruptBackup
        }
    }

    private static func lockStage(_ folder: URL) -> Int32? {
        let handle = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard handle >= 0 else { return nil }
        guard flock(handle, LOCK_EX | LOCK_NB) == 0 else {
            close(handle)
            return nil
        }
        return handle
    }

    private func removeAbandonedStages() {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        guard let folders = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: Array(keys)
        ) else { return }
        let cutoff = Date(timeIntervalSinceNow: -60)
        for folder in folders {
            let name = folder.lastPathComponent
            guard name.hasPrefix(Self.stagingPrefix),
                  UUID(uuidString: String(name.dropFirst(Self.stagingPrefix.count))) != nil,
                  let attributes = try? folder.resourceValues(forKeys: keys),
                  let date = attributes.contentModificationDate, date < cutoff,
                  let lock = Self.lockStage(folder) else { continue }
            // Protect the short window between directory creation and taking the lock.
            BackupStage(directory: folder, lock: lock).remove()
        }
    }

    private struct Metadata: Codable {
        let photo: PhotoDescriptor
        let fileExtension: String
    }
}

struct BackupStage: Sendable {
    let directory: URL
    let lock: Int32

    func remove() {
        try? FileManager.default.removeItem(at: directory)
        close(lock)
    }
}
