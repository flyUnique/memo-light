import BackupLAN
import Foundation

enum PairingChannel: CaseIterable {
    case localNetwork, tailscale, relay

    init(_ route: BackupAccessRoute) {
        switch route {
        case .localNetwork: self = .localNetwork
        case .tailscale: self = .tailscale
        case .relay: self = .relay
        }
    }

    var title: String {
        switch self {
        case .localNetwork: "局域网"
        case .tailscale: "Tailscale"
        case .relay: "公网中继"
        }
    }

    var connectionHelp: String {
        switch self {
        case .localNetwork: "请检查两台设备是否连接同一局域网，并允许 Memolight 访问本地网络。"
        case .tailscale: "请确认两台设备已连接同一 Tailscale 网络，并允许 iPhone 访问此 Mac。"
        case .relay: "请检查网络、中继服务器地址和 TLS 端口，再重新配对。"
        }
    }
}

#if os(macOS)
struct PairingChannelForm {
    var channel = PairingChannel.localNetwork {
        didSet { if channel != oldValue { relayAccessKey = "" } }
    }
    var tailscaleHost = ""
    var relayHost = "" {
        didSet { if relayHost != oldValue { relayAccessKey = "" } }
    }
    var relayPort = "443" {
        didSet { if relayPort != oldValue { relayAccessKey = "" } }
    }
    // A creation key belongs only to the chosen server and this window.
    var relayAccessKey = ""

    func route() throws -> BackupAccessRoute {
        switch channel {
        case .localNetwork:
            return .localNetwork
        case .tailscale:
            return try BackupAccessRoute.tailscale(host: tailscaleHost).validated()
        case .relay:
            guard let port = UInt16(relayPort.trimmingCharacters(in: .whitespacesAndNewlines)), port > 0 else {
                throw InputError.port
            }
            let route = try BackupAccessRoute.relay(host: relayHost, port: port).validated()
            guard BackupAccessRoute.isValidRelayAccessKey(relayAccessKey) else { throw InputError.key }
            return route
        }
    }

    var guidance: String? {
        switch channel {
        case .localNetwork:
            return nil
        case .tailscale where tailscaleHost.isEmpty:
            return "输入此 Mac 的 Tailscale IP 地址或以 .ts.net 结尾的完整域名。"
        case .relay where relayHost.isEmpty:
            return "输入中继服务管理员提供的服务器地址、TLS 端口和访问密钥。"
        default:
            do {
                _ = try route()
                return nil
            } catch {
                return (error as? LocalizedError)?.errorDescription
            }
        }
    }

    private enum InputError: LocalizedError {
        case port, key

        var errorDescription: String? {
            switch self {
            case .port: "请输入 1 至 65535 之间的 TLS 端口。"
            case .key: "请输入管理员提供的 64 位十六进制中继访问密钥。"
            }
        }
    }
}
#endif
