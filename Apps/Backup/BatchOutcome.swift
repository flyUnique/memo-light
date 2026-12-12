/// Both directions and every device row describe the same acknowledged counts.
enum BatchOutcome {
    static func title(total: Int, skipped: Int, failed: Int, pending: Int, acknowledged: Bool = true, web: Bool = false) -> String {
        if web {
            if pending > 0 { return "发送中断 · 还有 \(pending) 张未确认" }
            if !acknowledged { return "发送中断 · 批次完成状态未确认" }
            if failed > 0 { return "网页收到 \(total - failed) 张，\(failed) 张失败" }
            return "网页已接收"
        }
        if pending > 0 { return "备份中断 · 还有 \(pending) 张未确认" }
        if !acknowledged { return "备份中断 · 批次完成状态未确认" }
        if total > 0 && failed == total { return "本批照片备份失败 · 0 张成功" }
        if failed > 0 { return "部分照片备份失败 · \(total - failed) 张成功，\(failed) 张失败" }
        if total > 0 && skipped == total { return "\(total) 张均已备份" }
        return "备份完成"
    }
}
