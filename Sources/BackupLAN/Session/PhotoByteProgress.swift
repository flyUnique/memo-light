import BackupCore

/// Emits the first chunk, periodic updates, and the exact final byte count.
struct PhotoByteProgress {
    private var nextUpdate: ContinuousClock.Instant?

    mutating func report(bytes: Int64, totalBytes: Int64) -> PhotoTransferProgress? {
        let now = ContinuousClock.now
        if let nextUpdate, now < nextUpdate, bytes < totalBytes { return nil }
        nextUpdate = now.advanced(by: .milliseconds(150))
        return .transferring(bytes: bytes, totalBytes: totalBytes)
    }
}
