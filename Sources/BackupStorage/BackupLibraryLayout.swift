import BackupCore
import Darwin
import Foundation

struct BackupLibraryLayout: Sendable {
    let root: URL
    private let device: dev_t
    private let inode: ino_t
    // A mount or folder replacement at the same path must never reuse an old inventory.
    struct Identity: Hashable, Sendable {
        let path: String
        let device: dev_t
        let inode: ino_t
    }
    var identity: Identity { Identity(path: root.standardizedFileURL.path, device: device, inode: inode) }
    private let cacheableVolume: Bool
    private static let stagingPrefix = ".pending-"
    private static let metadataLimit = 16 * 1024
    private static let unavailableRoot = BackupError.storage("无法打开备份目录。请重新选择备份位置。")

    init(root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var status = stat()
        guard lstat(root.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else { throw Self.unavailableRoot }
        device = status.st_dev
        inode = status.st_ino
        cacheableVolume = BackupFileRevision.supportsCaching(at: root)
    }

    func checkRoot() throws {
        var current = stat()
        guard lstat(root.path, &current) == 0, current.st_dev == device, current.st_ino == inode,
              current.st_mode & S_IFMT == S_IFDIR else { throw Self.unavailableRoot }
    }

    func prepare() throws {
        let marker = root.appendingPathComponent(".memolight-format")
        let version = Data("1\n".utf8)
        if !FileManager.default.fileExists(atPath: marker.path) {
            let stage = try makeStage()
            defer { stage.remove() }
            let proposedMarker = stage.directory.appendingPathComponent("format")
            try version.write(to: proposedMarker)
            _ = try publish(proposedMarker, to: marker)
        }
        let descriptor = open(marker.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ELOOP { throw BackupError.incompatibleLibrary }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              try handle.read(upToCount: version.count + 1) == version else {
            throw BackupError.incompatibleLibrary
        }
        removeAbandonedStages()
    }

    func directory(for digest: String) -> URL {
        root.appendingPathComponent(digest, isDirectory: true)
    }

    func makeStage() throws -> BackupStage {
        try checkRoot()
        let folder = root.appendingPathComponent(Self.stagingPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        guard let lock = Self.lockStage(folder) else {
            try? FileManager.default.removeItem(at: folder)
            throw BackupError.storage("无法锁定备份临时文件夹。请检查目录权限。")
        }
        return BackupStage(directory: folder, lock: lock)
    }

    func finishStage(_ stage: BackupStage, payload: URL, photo: PhotoDescriptor) throws {
        try checkRoot()
        let format = try PhotoFileFormat.identify(payload)
        let file = stage.directory.appendingPathComponent("photo.\(format.rawValue)")
        try FileManager.default.moveItem(at: payload, to: file)
        let entry = Metadata(photo: photo, fileExtension: format.rawValue)
        try JSONEncoder().encode(entry).write(to: stage.directory.appendingPathComponent("metadata.json"))
    }

    /// Publishes an item within this library without replacing an existing destination.
    func publish(_ staged: URL, to destination: URL) throws -> Bool {
        try checkRoot()
        if renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return true }
        let failure = errno
        if failure == EEXIST { return false }
        throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
    }

    func entryNames() throws -> [String] {
        try checkRoot()
        return try FileManager.default.contentsOfDirectory(atPath: root.path)
    }

    func openRoot() throws -> Int32 {
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.unavailableRoot }
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_dev == device, status.st_ino == inode else {
            close(fd)
            throw Self.unavailableRoot
        }
        return fd
    }

    func record(for digest: String, in rootFD: Int32, cached: BackupRecord? = nil) throws -> BackupRecord {
        do {
            let folder = openat(rootFD, digest, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard folder >= 0 else { throw BackupError.corruptBackup }
            defer { close(folder) }
            let fd = openat(folder, "metadata.json", O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw BackupError.corruptBackup }
            defer { close(fd) }
            var metadata = stat()
            guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
                  metadata.st_size <= Self.metadataLimit else { throw BackupError.corruptBackup }
            let revision = BackupFileRevision(metadata)
            let reusableMetadata = cacheableVolume && metadata.st_dev == device && revision == cached?.metadataRevision
            let photo: PhotoDescriptor
            let name: String
            if let cached, reusableMetadata {
                photo = cached.photo
                name = cached.fileURL.lastPathComponent
            } else {
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                guard let bytes = try handle.read(upToCount: Self.metadataLimit + 1),
                      bytes.count <= Self.metadataLimit else { throw BackupError.corruptBackup }
                let entry = try JSONDecoder().decode(Metadata.self, from: bytes)
                guard entry.photo.isValid, entry.photo.digest == digest,
                      PhotoFileFormat(rawValue: entry.fileExtension) != nil else { throw BackupError.corruptBackup }
                photo = entry.photo
                name = "photo.\(entry.fileExtension)"
            }
            var file = stat()
            guard fstatat(folder, name, &file, AT_SYMLINK_NOFOLLOW) == 0,
                  file.st_mode & S_IFMT == S_IFREG, file.st_size == photo.byteCount else {
                throw BackupError.corruptBackup
            }
            let fileRevision = BackupFileRevision(file)
            if let cached, reusableMetadata, file.st_dev == device, fileRevision == cached.fileRevision { return cached }
            return BackupRecord(photo: photo, fileURL: directory(for: digest).appendingPathComponent(name),
                                metadataRevision: revision, fileRevision: fileRevision, thumbnailID: UUID())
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
        guard let names = try? entryNames() else { return }
        let cutoff = Date(timeIntervalSinceNow: -60)
        for name in names {
            guard name.hasPrefix(Self.stagingPrefix),
                  UUID(uuidString: String(name.dropFirst(Self.stagingPrefix.count))) != nil else { continue }
            let folder = root.appendingPathComponent(name, isDirectory: true)
            guard let attributes = try? folder.resourceValues(forKeys: keys),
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
        defer { close(lock) }
        var locked = stat(), current = stat()
        guard fstat(lock, &locked) == 0, lstat(directory.path, &current) == 0,
              current.st_dev == locked.st_dev, current.st_ino == locked.st_ino else { return }
        try? FileManager.default.removeItem(at: directory)
    }
}
