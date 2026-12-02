/// The current counts for a single run. Interrupted items remain pending.
public struct BackupProgress: Equatable, Sendable {
    public let total: Int
    public internal(set) var stored = 0
    public internal(set) var skipped = 0
    public private(set) var failures: [String] = []
    /// Distinct reasons for display, shared by snapshots until a new reason appears.
    public private(set) var failureMessages: Set<String> = []
    public internal(set) var interrupted = false

    public var pending: Int { total - completed }
    public var completed: Int { stored + skipped + failures.count }

    public init(total: Int) { self.total = total }

    mutating func recordFailure(_ message: String) {
        failures.append(message)
        if !failureMessages.contains(message) { failureMessages.insert(message) }
    }
}
