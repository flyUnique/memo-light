/// The local response to a batch offer. A busy recipient allows retry on the same link.
public enum LANBatchDecision: Sendable {
    case accept, decline, busy
}

/// Progress confirmed by the receiver for one approved batch.
public struct LANBatchUpdate: Equatable, Sendable {
    public let total: Int
    public private(set) var stored = 0
    public private(set) var skipped = 0
    public private(set) var failed = 0
    public private(set) var isFinished = false
    public var completed: Int { stored + skipped + failed }
    public var pending: Int { total - completed }

    init(total: Int) {
        self.total = total
    }

    mutating func record(_ outcome: LANMessage) -> Bool {
        switch outcome {
        case .committed(_, .stored): stored += 1
        case .committed(_, .alreadyPresent), .presence(_, .alreadyPresent): skipped += 1
        case .itemError: failed += 1
        default: return false
        }
        return true
    }

    func canFinish(failed: Int) -> Bool {
        failed >= self.failed && failed == total - stored - skipped
    }

    mutating func finish(failed: Int) throws {
        guard canFinish(failed: failed) else { throw LANError.invalidMessage }
        self.failed = failed
        isFinished = true
    }
}
