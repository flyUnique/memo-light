import Foundation

public enum LANError: Error, LocalizedError, Equatable, Sendable {
    case invalidInvitation
    case invalidTailscaleAddress
    case invalidRelayAddress
    case tailscaleUnavailable
    case relayUnavailable
    case relayAccessDenied
    case invitationExpired
    case clockMismatch
    case invitationUsed
    case authenticationFailed
    case incompatibleVersion
    case invalidMessage
    case networkUnavailable
    case timedOut
    case sessionBusy
    case invalidBatch
    case batchApprovalRequired
    /// Carries the platform diagnostic for local inspection.
    case identityUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .invalidTailscaleAddress: "请输入此设备的 Tailscale 地址或以 .ts.net 结尾的完整设备名。"
        case .invalidRelayAddress: "请输入中继服务器的主机名或 IP 地址，以及有效端口。"
        case .relayUnavailable: "无法安全连接中继服务器，请检查服务器地址、证书和网络连接。"
        case .relayAccessDenied: "中继服务器未接受邀请，请检查中继访问密钥和服务容量后重试。"
        case .tailscaleUnavailable: "无法使用此 Tailscale 地址。请确认 Tailscale 已连接，并核对创建邀请的设备地址。"
        case .invalidInvitation: "配对码无效，请使用对方设备上「光影拾记」生成的配对码。"
        case .invitationExpired: "配对码已过期，请在创建邀请的设备上生成新的配对码。"
        case .clockMismatch: "无法核实邀请，请将两台设备的时间设为自动，再重新配对。"
        case .invitationUsed: "配对码已使用，请在创建邀请的设备上重新配对。"
        case .authenticationFailed: "未能验证配对身份，请重新获取对方设备的配对码。"
        case .incompatibleVersion: "两端的「光影拾记」版本不兼容，请更新后重试。"
        case .invalidMessage: "连接收到了无效消息。"
        case .networkUnavailable: "设备连接失败，请检查网络、接入渠道和相应的网络权限。"
        case .timedOut: "设备连接超时，请检查两端的网络连接后重试。"
        case .sessionBusy: "当前连接正在处理另一个操作。"
        case .invalidBatch: "当前备份批次的照片数量无效，或批次尚未开始。"
        case .batchApprovalRequired: "接收端确认这一批照片后才能传输。"
        case .identityUnavailable: "无法读取或创建本机配对身份，请检查应用存储后重试。"
        }
    }
}
