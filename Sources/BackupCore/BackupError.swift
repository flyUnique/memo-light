import Foundation

public enum BackupError: Error, LocalizedError, Equatable, Sendable {
    case disconnected, integrity, unsupportedFormat, corruptBackup, incompatibleLibrary
    case sourceUnavailable, invalidDescriptor
    /// The message must be safe to present to the user.
    case rejected(String), storage(String)

    public var errorDescription: String? {
        switch self {
        case .disconnected: "连接已中断，可以重新配对后重试。"
        case .integrity: "照片未通过完整性校验。"
        case .unsupportedFormat: "照片格式不支持或文件异常，请重新选择完整的 JPEG、HEIC 或 PNG 静态照片。"
        case .corruptBackup: "已有备份无法通过校验，请检查备份文件。"
        case .incompatibleLibrary: "当前版本的「光影拾记」无法读取此备份库。"
        case .sourceUnavailable: "本机无法读取原件。若照片在 iCloud，请先下载原件。"
        case .invalidDescriptor: "照片信息无效。"
        case let .rejected(message), let .storage(message): message
        }
    }
}
