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
    public private(set) var failureMessages: Set<String> = []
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
        case .itemError(_, let failure):
            failed += 1
            if failure.code == .storage {
                failureMessages.insert("本机无法保存照片。请检查存储空间和备份库权限。")
            } else if failure.code == .sourceUnavailable {
                failureMessages.insert("发送端无法读取原件。请在发送设备检查照片权限或下载原件。")
            } else if let message = failure.error.errorDescription {
                failureMessages.insert(message)
            }
        default: return false
        }
        return true
    }

    func canFinish(failed: Int) -> Bool {
        failed >= self.failed && failed == total - stored - skipped
    }

    mutating func finish(failed: Int) throws {
        guard canFinish(failed: failed) else { throw LANError.invalidMessage }
        if failed > self.failed {
            failureMessages.insert("有原件未能从发送端传来。请在发送设备检查原件和照片权限。")
        }
        self.failed = failed
        isFinished = true
    }
}
