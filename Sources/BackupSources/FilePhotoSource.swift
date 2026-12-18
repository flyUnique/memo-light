import BackupCore
import Foundation

/// Stages regular files selected by the user under the source URLs' security scopes.
public struct FilePhotoSource: PhotoSource {
    private let files: [URL]
    public let itemIDs: [SourceItemID]

    public init(files: [URL]) {
        self.files = files
        itemIDs = files.indices.map { SourceItemID(String($0)) }
    }

    public func prepare(_ item: SourceItemID) async throws -> PreparedPhoto {
        guard let index = Int(item.value), files.indices.contains(index), itemIDs[index] == item else {
            throw BackupError.sourceUnavailable
        }
        let file = files[index]
        try Task.checkCancellation()
        let accessed = file.startAccessingSecurityScopedResource()
        defer { if accessed { file.stopAccessingSecurityScopedResource() } }

        return try await PreparedPhoto(staging: file.lastPathComponent) { snapshot in
            let values = try file.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { throw BackupError.sourceUnavailable }
            try FileManager.default.copyItem(at: file, to: snapshot)
        }
    }
}

public extension PreparedPhoto {
    /// Writes a private snapshot. The writer must finish and close its file before returning.
    /// On failure or cancellation this initializer removes the partial file. Only the sender
    /// sees staging errors, before sending a probe or opening a remote body.
    init(staging displayName: String, write: (URL) async throws -> Void) async throws {
        try Task.checkCancellation()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try await write(file)
            try Task.checkCancellation()
            try self.init(ownedSnapshot: file, displayName: displayName)
        } catch {
            try? FileManager.default.removeItem(at: file)
            try Task.checkCancellation()
            if error is CancellationError || error is BackupError { throw error }
            throw snapshotFailure(error)
        }
    }

    /// Takes ownership of a dedicated regular snapshot file on success.
    /// If initialization fails, the caller still owns the file and must clean it up.
    init(ownedSnapshot: URL, displayName: String) throws {
        guard let values = try? ownedSnapshot.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true, let size = values.fileSize else {
            throw stagingFailure
        }
        do {
            _ = try validatePNGIfPresent(at: ownedSnapshot)
        } catch where error is BackupError || error is CancellationError {
            throw error
        } catch {
            throw stagingFailure
        }
        try self.init(
            displayName: displayName,
            byteCount: Int64(size),
            open: { try FilePhotoBody(url: ownedSnapshot) },
            discard: { try? FileManager.default.removeItem(at: ownedSnapshot) }
        )
    }
}

private let stagingFailure = BackupError.storage("本机无法暂存原件，请检查可用空间和临时文件夹权限后重试。")

private func snapshotFailure(_ error: Error) -> BackupError {
    // A copy can fail at either end. Providers may wrap a disk error in their own domain.
    var cause: NSError? = error as NSError
    for _ in 0..<8 {
        guard let current = cause else { break }
        if let cocoa = current as? CocoaError,
           [.fileWriteOutOfSpace, .fileWriteVolumeReadOnly, .fileWriteNoPermission,
            .fileWriteFileExists, .fileWriteUnknown].contains(cocoa.code) { return stagingFailure }
        if let posix = current as? POSIXError, [.ENOSPC, .EDQUOT, .EROFS, .EFBIG].contains(posix.code) {
            return stagingFailure
        }
        cause = current.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    return .sourceUnavailable
}

private actor FilePhotoBody: PhotoBody {
    private let handle: FileHandle
    private var closed = false

    init(url: URL) throws {
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw stagingFailure
        }
    }

    func read(maxBytes: Int) throws -> Data? {
        try Task.checkCancellation()
        guard !closed, maxBytes > 0 else { throw BackupError.sourceUnavailable }
        do {
            // A fast series of actor calls may share one autorelease scope while hashing.
            return try autoreleasepool { try handle.read(upToCount: maxBytes) }
        } catch {
            throw stagingFailure
        }
    }

    func close() {
        guard !closed else { return }
        try? handle.close()
        closed = true
    }
}
