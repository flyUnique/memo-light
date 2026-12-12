import Foundation

/// A sequential reader owned and closed by the caller who opened it.
public protocol PhotoBody: Sendable {
    /// Pulls one nonempty chunk of at most `maxBytes` bytes, or `nil` at the end of the body.
    func read(maxBytes: Int) async throws -> Data?

    /// Releases the reader's resources after reading succeeds, fails, or is cancelled.
    func close() async
}

/// Looks up and publishes photos in one destination's backup library.
public protocol BackupReceiver: Sendable {
    /// Returns `.alreadyPresent` only if the existing backup passes integrity checks.
    func probe(_ photo: PhotoDescriptor) async throws -> PhotoPresence

    /// Validates the full body before reporting success and publishes at most one copy per digest.
    /// Borrows the body for this call. The caller remains responsible for closing it.
    func commit(_ photo: PhotoDescriptor, body: any PhotoBody) async throws -> PhotoCommit

    /// Reports local transfer progress when the transport supports it.
    /// The caller clears the photo after observing the result.
    func commit(_ photo: PhotoDescriptor, body: any PhotoBody, onPhotoProgress: PhotoProgressObserver?) async throws -> PhotoCommit
}

public extension BackupReceiver {
    func commit(_ photo: PhotoDescriptor, body: any PhotoBody, onPhotoProgress: PhotoProgressObserver?) async throws -> PhotoCommit {
        try await commit(photo, body: body)
    }
}

package let photoProbeGroupLimit = 4

package struct PhotoProbeResults: Sendable {
    package let replies: [Result<PhotoPresence, BackupError>]
    package let interrupted: Bool

    package init(replies: [Result<PhotoPresence, BackupError>], interrupted: Bool = false) {
        self.replies = replies
        self.interrupted = interrupted
    }
}

package protocol BatchedPhotoProbeReceiver: BackupReceiver {
    /// Checks valid descriptors in order. An interruption can return a prefix of verified replies.
    func probeTogether(_ photos: [PhotoDescriptor]) async throws -> PhotoProbeResults
}

// Keep the negotiated window within a single probe group (at most 224 KiB of small originals).
package let smallPhotoLimit: Int64 = 56 * 1024

package struct PhotoUpload: Sendable {
    package let descriptor: PhotoDescriptor
    package let body: any PhotoBody
}

package protocol GroupedPhotoReceiver: BatchedPhotoProbeReceiver {
    /// A peer without an advertised window continues to use the serial commit path.
    var commitWindow: Int { get async }
    /// Return only a verified prefix on interruption. The caller owns and closes the readers.
    func commitTogether(_ uploads: [PhotoUpload], onPhotoProgress: PhotoProgressObserver?) async
        -> [Result<PhotoCommit, BackupError>]
}

/// An item identifier meaningful only to the source that provided it.
public struct SourceItemID: Hashable, Sendable {
    public let value: String
    public init(_ value: String) { self.value = value }
}

public protocol PhotoSource: Sendable {
    /// Transfers ownership of a snapshot of the selected original to the caller.
    /// The source cleans up any temporary data when preparation fails.
    func prepare(_ item: SourceItemID) async throws -> PreparedPhoto
}

/// Owns a stable snapshot that can be opened for both hashing and uploading.
/// The caller closes any readers before discarding the snapshot.
public struct PreparedPhoto: Sendable {
    public let displayName: String
    public let byteCount: Int64
    private let openReader: @Sendable () throws -> any PhotoBody
    private let discardSnapshot: @Sendable () -> Void

    /// `open` must create a fresh reader for the same bytes each time.
    /// `discard` releases the snapshot's resources, leaving the original unchanged.
    public init(
        displayName: String,
        byteCount: Int64,
        open: @escaping @Sendable () throws -> any PhotoBody,
        discard: @escaping @Sendable () -> Void
    ) throws {
        guard byteCount > 0 else { throw BackupError.sourceUnavailable }
        self.displayName = displayName
        self.byteCount = byteCount
        openReader = open
        discardSnapshot = discard
    }

    public func open() throws -> any PhotoBody { try openReader() }

    public func discard() { discardSnapshot() }
}
