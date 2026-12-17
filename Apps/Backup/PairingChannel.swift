import BackupLAN
import BackupStorage
import Foundation

enum PairingChannel: String, CaseIterable, Sendable {
    case localNetwork, tailscale, relay, bluetooth

    init(_ route: BackupAccessRoute) {
        switch route {
        case .localNetwork: self = .localNetwork
        case .tailscale: self = .tailscale
        case .relay: self = .relay
        }
    }

    var storedProfile: SavedConnectionSettings.Profile? {
        switch self {
        case .localNetwork, .bluetooth: nil
        case .tailscale: .tailscale
        case .relay: .relay
        }
    }

    var title: String {
        switch self {
        case .localNetwork: "局域网"
        case .tailscale: "Tailscale"
        case .relay: "公网中继"
        case .bluetooth: "蓝牙"
        }
    }

    var connectionHelp: String {
        switch self {
        case .localNetwork: "请检查两台设备是否连接同一局域网，并允许「光影拾记」访问本地网络。"
        case .tailscale: "请确认两台设备已连接同一 Tailscale 网络，并允许连接本次配对端口。"
        case .relay: "请检查网络、中继服务器地址和 TLS 端口，再重新配对。"
        case .bluetooth: "请让设备靠近，确认两端蓝牙已开启并允许光影拾记使用蓝牙，然后重试。"
        }
    }
}

struct PairingChannelForm: Equatable {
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
        tailscaleHost = settings.tailscaleHost
        relayHost = settings.relayHost
        relayPort = String(settings.relayPort)
        relayAccessKey = settings.relayAccessKey
    }

    func matches(_ other: Self, for profile: SavedConnectionSettings.Profile) -> Bool {
        switch profile {
        case .tailscale: tailscaleHost == other.tailscaleHost
        case .relay: relayHost == other.relayHost && relayPort == other.relayPort && relayAccessKey == other.relayAccessKey
        }
    }

    mutating func replace(_ profile: SavedConnectionSettings.Profile, with other: Self) {
        switch profile {
        case .tailscale:
            tailscaleHost = other.tailscaleHost
        case .relay:
            relayHost = other.relayHost
            relayPort = other.relayPort
            relayAccessKey = other.relayAccessKey
        }
    }

    func settings(for profile: SavedConnectionSettings.Profile, updating previous: SavedConnectionSettings) throws -> SavedConnectionSettings {
        var result = previous
        switch profile {
        case .tailscale:
            if tailscaleHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                result.tailscaleHost = ""
            } else if case let .tailscale(host) = try route(for: .tailscale) {
                result.tailscaleHost = host
            }
        case .relay:
            if clearsRelay(previous) {
                result.relayHost = ""
                result.relayPort = 443
                result.relayAccessKey = ""
            } else if case let .relay(host, validatedPort) = try route(for: .relay) {
                result.relayHost = host
                result.relayPort = validatedPort
                result.relayAccessKey = relayAccessKey
            }
        }
        return result
    }

    private func clearsRelay(_ previous: SavedConnectionSettings) -> Bool {
        let port = relayPort.trimmingCharacters(in: .whitespacesAndNewlines)
        return relayHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && relayAccessKey.isEmpty
            && (port.isEmpty || port == "443" || port == String(previous.relayPort))
    }

    private var portNumber: UInt16? {
        let value = relayPort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.allSatisfy({ (48...57).contains($0) }), let port = UInt16(value), port > 0 else { return nil }
        return port
    }

    struct RelayIssues {
        var host: String?
        var port: String?
        var key: String?
    }

    func relayIssues(updating previous: SavedConnectionSettings) -> RelayIssues {
        var issues = RelayIssues()
        guard !clearsRelay(previous) else { return issues }
        // Check the host independently so an invalid port does not hide an address error.
        if (try? BackupAccessRoute.relay(host: relayHost, port: 443).validated()) == nil {
            issues.host = "请输入中继服务器的主机名或 IP 地址，无需填写协议或端口。"
        }
        if portNumber == nil { issues.port = InputError.port.errorDescription }
        if !BackupAccessRoute.isValidRelayAccessKey(relayAccessKey) {
            let changed = !previous.relayHost.isEmpty && (relayHost != previous.relayHost || portNumber != previous.relayPort)
            issues.key = changed && relayAccessKey.isEmpty ? "服务器或端口已更改，请重新输入中继访问密钥。" : InputError.key.errorDescription
        }
        return issues
    }

    func route(for profile: PairingChannel) throws -> BackupAccessRoute? {
        switch profile {
        case .localNetwork:
            return .localNetwork
        case .bluetooth:
            return nil
        case .tailscale:
            return try BackupAccessRoute.tailscale(host: tailscaleHost).validated()
        case .relay:
            guard let port = portNumber else { throw InputError.port }
            let route = try BackupAccessRoute.relay(host: relayHost, port: port).validated()
            guard BackupAccessRoute.isValidRelayAccessKey(relayAccessKey) else { throw InputError.key }
            return route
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
