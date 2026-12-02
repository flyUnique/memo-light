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

        let snapshot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { throw BackupError.sourceUnavailable }
            try FileManager.default.copyItem(at: file, to: snapshot)
            try Task.checkCancellation()
            return try PreparedPhoto(ownedSnapshot: snapshot, displayName: file.lastPathComponent)
        } catch {
            try? FileManager.default.removeItem(at: snapshot)
            if error is CancellationError { throw error }
            throw BackupError.sourceUnavailable
        }
    }
}

public extension PreparedPhoto {
    /// Takes ownership of a dedicated regular snapshot file on success.
    /// If initialization fails, the caller still owns the file and must clean it up.
    init(ownedSnapshot: URL, displayName: String) throws {
        guard let values = try? ownedSnapshot.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true, let size = values.fileSize else {
            throw BackupError.sourceUnavailable
        }
        try self.init(
            displayName: displayName,
            byteCount: Int64(size),
            open: { try FilePhotoBody(url: ownedSnapshot) },
            discard: { try? FileManager.default.removeItem(at: ownedSnapshot) }
        )
    }
}

private actor FilePhotoBody: PhotoBody {
    private let handle: FileHandle
    private var closed = false

    init(url: URL) throws {
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw BackupError.sourceUnavailable
        }
    }

    func read(maxBytes: Int) throws -> Data? {
        try Task.checkCancellation()
        guard !closed, maxBytes > 0 else { throw BackupError.sourceUnavailable }
        do {
            // A fast series of actor calls may share one autorelease scope while hashing.
            return try autoreleasepool { try handle.read(upToCount: maxBytes) }
        } catch {
            throw BackupError.sourceUnavailable
        }
    }

    func close() {
        guard !closed else { return }
        try? handle.close()
        closed = true
    }
}
