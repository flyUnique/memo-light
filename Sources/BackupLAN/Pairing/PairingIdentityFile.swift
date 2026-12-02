import Darwin
import Foundation

enum PairingIdentityFile {
    private static let filename = "identity-v1.plist"
    private static let pendingFilename = ".pending-identity-v1"
    private static let sizeLimit = 16 * 1024
    private static let unavailable = LANError.identityUnavailable("Local identity storage unavailable")

    static func installationDirectory() throws -> URL {
        guard let support = try? FileManager.default.url(for: .applicationSupportDirectory,
                                                         in: .userDomainMask, appropriateFor: nil, create: true) else {
            throw unavailable
        }
        #if os(iOS)
        let root = support.appendingPathComponent("MemolightPairing", isDirectory: true)
        #else
        let root = support.appendingPathComponent("Memolight", isDirectory: true)
        #endif
        try withPrivateDirectory(root) { _ in }
        return root.appendingPathComponent("Identity", isDirectory: true)
    }

    static func loadOrCreate(in directory: URL, create: () throws -> Data) throws -> Data {
        try withPrivateDirectory(directory) { directoryFD in
            // The descriptor releases the lock on exit, even when a writer is killed.
            guard flock(directoryFD, LOCK_EX) == 0 else { throw unavailable }
            try excludeFromBackup(directory)
            guard unlinkat(directoryFD, pendingFilename, 0) == 0 || errno == ENOENT else { throw unavailable }
            if let bytes = try read(in: directoryFD) { return bytes }

            let data = try create()
            let fd = openat(directoryFD, pendingFilename, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw unavailable }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer {
                try? handle.close()
                unlinkat(directoryFD, pendingFilename, 0)
            }
            guard fchmod(fd, 0o600) == 0 else { throw unavailable }
            try excludeFromBackup(directory.appendingPathComponent(pendingFilename))
            try handle.write(contentsOf: data)
            try handle.synchronize()

            guard renameatx_np(directoryFD, pendingFilename, directoryFD, filename, UInt32(RENAME_EXCL)) == 0 else {
                throw unavailable
            }
            return data
        }
    }

    private static func withPrivateDirectory<T>(_ directory: URL, _ body: (Int32) throws -> T) throws -> T {
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        let parent = open(directory.deletingLastPathComponent().path, flags)
        guard parent >= 0 else { throw unavailable }
        defer { close(parent) }
        let name = directory.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..",
              mkdirat(parent, name, 0o700) == 0 || errno == EEXIST else { throw unavailable }
        let fd = openat(parent, name, flags)
        guard fd >= 0 else { throw unavailable }
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_uid == geteuid(),
              status.st_mode & 0o7777 == 0o700 else { throw unavailable }
        return try body(fd)
    }

    private static func read(in directoryFD: Int32) throws -> Data? {
        let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        let fd = openat(directoryFD, filename, flags)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw unavailable
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              status.st_uid == geteuid(), status.st_mode & 0o7777 == 0o600, status.st_nlink == 1,
              status.st_size > 0, status.st_size <= sizeLimit,
              let data = try handle.read(upToCount: sizeLimit + 1), data.count == status.st_size else {
            throw unavailable
        }
        return data
    }

    private static func excludeFromBackup(_ item: URL) throws {
        var url = item
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try url.setResourceValues(attributes)
    }
}
