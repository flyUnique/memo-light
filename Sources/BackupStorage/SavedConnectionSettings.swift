/// Reusable endpoint parameters for this Mac. The relay credential belongs to its host and port.
public struct SavedConnectionSettings: Equatable, Sendable {
    public var tailscaleHost: String
    public var relayHost: String
    public var relayPort: UInt16
    public var relayAccessKey: String

    /// Creates a profile with optional remote endpoints and a default TLS port of 443.
    public init(tailscaleHost: String = "", relayHost: String = "",
                relayPort: UInt16 = 443, relayAccessKey: String = "") {
        self.tailscaleHost = tailscaleHost
        self.relayHost = relayHost
        self.relayPort = relayPort
        self.relayAccessKey = relayAccessKey
    }
}
