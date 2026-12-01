import BackupCore
import CryptoKit
import Darwin
import Foundation

/// Protects the credential in SQLite with an installation key kept outside the database.
struct RelayCredentialProtection {
    let directory: URL
    private let filename = "wrapping-key-v1"
    private let unavailable = BackupError.storage("无法读取或保存中继访问密钥，请检查本机配置及其密钥文件。")

    func seal(_ credential: String, host: String, port: UInt16) throws -> Data {
        guard !host.isEmpty, credential.utf8.count == 64,
              credential.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
        else { throw unavailable }
        do {
            let box = try AES.GCM.seal(Data(credential.utf8), using: wrappingKey(create: true),
                                       authenticating: associatedData(host, port))
            guard let combined = box.combined else { throw unavailable }
            return combined
        } catch { throw unavailable }
    }

    func open(_ encrypted: Data, host: String, port: UInt16) throws -> String {
        do {
            let box = try AES.GCM.SealedBox(combined: encrypted)
            let data = try AES.GCM.open(box, using: wrappingKey(create: false), authenticating: associatedData(host, port))
            guard let credential = String(data: data, encoding: .utf8) else { throw unavailable }
            return credential
        } catch { throw unavailable }
    }

    private func associatedData(_ host: String, _ port: UInt16) -> Data {
        Data("Memolight relay credential v1\n\(host.lowercased())\n\(port)".utf8)
    }

    private func wrappingKey(create: Bool) throws -> SymmetricKey {
        if create {
            guard mkdir(directory.path, 0o700) == 0 || errno == EEXIST else { throw unavailable }
        }
        let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw unavailable }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700,
              flock(fd, LOCK_EX) == 0 else { throw unavailable }
        if let bytes = try readKey(in: fd) { return SymmetricKey(data: bytes) }
        guard create else { throw unavailable }
        try excludeFromBackup(directory)
        let key = SymmetricKey(size: .bits256)
        let pending = ".pending-wrapping-key-v1"
        // A previous process can have stopped between the write and the exclusive rename.
        guard unlinkat(fd, pending, 0) == 0 || errno == ENOENT else { throw unavailable }
        let output = openat(fd, pending, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw unavailable }
        let file = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        defer {
            try? file.close()
            unlinkat(fd, pending, 0)
        }
        guard fchmod(output, 0o600) == 0 else { throw unavailable }
        try excludeFromBackup(directory.appendingPathComponent(pending))
        try file.write(contentsOf: key.withUnsafeBytes { Data($0) })
        try file.synchronize()
        guard renameatx_np(fd, pending, fd, filename, UInt32(RENAME_EXCL)) == 0,
              fsync(fd) == 0 else { throw unavailable }
        return key
    }

    private func readKey(in directoryFD: Int32) throws -> Data? {
        let fd = openat(directoryFD, filename, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw unavailable
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o600, info.st_nlink == 1, info.st_size == 32,
              let bytes = try file.read(upToCount: 33), bytes.count == 32 else { throw unavailable }
        return bytes
    }

    private func excludeFromBackup(_ item: URL) throws {
        var url = item
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }
}
