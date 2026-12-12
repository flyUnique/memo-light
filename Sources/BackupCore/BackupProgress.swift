/// The local stage of the current photo. A full byte count still awaits a commit.
public enum PhotoTransferProgress: Equatable, Sendable {
    case preparing
    case hashing
    case checkingExisting
    case waitingForOriginal
    case transferring(bytes: Int64, totalBytes: Int64)
    case finalizing(totalBytes: Int64)
}

/// Receives ordered local updates. A nil update clears the finished or failed photo.
public typealias PhotoProgressObserver = @Sendable (PhotoTransferProgress?) async -> Void

/// The current counts for a single run. Interrupted items remain pending.
public struct BackupProgress: Equatable, Sendable {
    public let total: Int
    public internal(set) var stored = 0
    public internal(set) var skipped = 0
    /// Includes failures whose per-item details are deferred until the batch ends.
    public private(set) var failed = 0
    public private(set) var failures: [String] = []
    /// Zero-based positions in the local selection. No identifiers are sent over the wire.
    public private(set) var failedIndices: [Int] = []
    /// Distinct reasons for display, shared by snapshots until a new reason appears.
    public private(set) var failureMessages: Set<String> = []
    public internal(set) var interrupted = false

    public var pending: Int { total - completed }
    public var completed: Int { stored + skipped + failed }

    public init(total: Int) { self.total = total }

    /// Keep counters and distinct messages live without retaining the runner's growing arrays.
    /// A completed or interrupted update includes all item details.
    public var displaySnapshot: Self {
        guard failed > 0, pending > 0, !interrupted else { return self }
        var summary = self
        summary.failures = []
        summary.failedIndices = []
        return summary
    }

    mutating func recordFailure(_ message: String, at index: Int) {
        failed += 1
        failedIndices.append(index)
        failures.append(message)
        if !failureMessages.contains(message) { failureMessages.insert(message) }
    }
}
