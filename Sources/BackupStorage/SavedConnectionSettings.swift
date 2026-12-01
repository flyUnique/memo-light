/// A saved Mac channel preference. The transfer protocol validates endpoints when configuring a channel.
public enum SavedAccessChannel: String, CaseIterable, Hashable, Sendable {
    case localNetwork, tailscale, relay
}

/// A snapshot of the Mac's editable connection preferences. The relay credential belongs to its host and port.
public struct SavedConnectionSettings: Equatable, Sendable {
    public var channel: SavedAccessChannel
    public var tailscaleHost: String
    public var relayHost: String
    public var relayPort: UInt16
    public var relayAccessKey: String

    /// Defaults to local-network discovery with no remote endpoints or credentials configured.
    public init(channel: SavedAccessChannel = .localNetwork, tailscaleHost: String = "",
                relayHost: String = "", relayPort: UInt16 = 443, relayAccessKey: String = "") {
        self.channel = channel
        self.tailscaleHost = tailscaleHost
        self.relayHost = relayHost
        self.relayPort = relayPort
        self.relayAccessKey = relayAccessKey
    }
}
