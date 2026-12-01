import BackupCore
import BackupLAN
import BackupStorage
import Foundation

typealias PairingChannel = SavedAccessChannel

extension SavedAccessChannel {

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
struct PairingChannelForm: Equatable {
    var channel = PairingChannel.localNetwork
    var direction = BackupDirection.iphoneToMac
    var tailscaleHost = ""
    var relayHost = "" {
        didSet { if relayHost != oldValue { relayAccessKey = "" } }
    }
    var relayPort = "443" {
        didSet { if relayPort != oldValue { relayAccessKey = "" } }
    }
    var relayAccessKey = ""

    init() {}

    init(_ configuration: LocalConfiguration) {
        let settings = configuration.connectionSettings
        direction = configuration.preferredDirection
        channel = settings.channel
        tailscaleHost = settings.tailscaleHost
        relayHost = settings.relayHost
        relayPort = String(settings.relayPort)
        relayAccessKey = settings.relayAccessKey
    }

    func settings(updating previous: SavedConnectionSettings) throws -> SavedConnectionSettings {
        var result = previous
        result.channel = channel
        let relayChanged = relayHost != previous.relayHost || relayPort != String(previous.relayPort)
            || relayAccessKey != previous.relayAccessKey
        let profiles: [(PairingChannel, Bool)] = [
            (.tailscale, channel == .tailscale || tailscaleHost != previous.tailscaleHost),
            (.relay, channel == .relay || relayChanged)
        ]
        for (profile, needsSave) in profiles where needsSave {
            let endpoint: BackupAccessRoute
            do {
                endpoint = try route(for: profile)
            } catch where profile != channel {
                throw InputError.incompleteProfile(profile)
            }
            switch endpoint {
            case .tailscale(let host):
                result.tailscaleHost = host
            case .relay(let host, let port):
                result.relayHost = host
                result.relayPort = port
                result.relayAccessKey = relayAccessKey
            case .localNetwork:
                break
            }
        }
        return result
    }

    func route() throws -> BackupAccessRoute { try route(for: channel) }

    private func route(for profile: PairingChannel) throws -> BackupAccessRoute {
        switch profile {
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
        case incompleteProfile(PairingChannel)

        var errorDescription: String? {
            switch self {
            case .port: "请输入 1 至 65535 之间的 TLS 端口。"
            case .key: "请输入管理员提供的 64 位十六进制中继访问密钥。"
            case .incompleteProfile(let profile): "请到「\(profile.title)」补全设置，或点「放弃修改」。"
            }
        }
    }
}
#endif
