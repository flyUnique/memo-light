import BackupCore
import Foundation
import Network

public actor LANHost {
    public nonisolated let invitation: LANInvitation
    /// One-use HTTPS link. Share only with the intended browser and never log its fragment.
    public nonisolated let webURL: URL?
    /// Alternative QR for clients without Bonjour. Shares the native invitation, pin and listener.
    public nonisolated let miniProgramPayload: String?
    private let listener: PairingListener
    private let port: UInt16
    private let supportsNearby: Bool

    private init(invitation: LANInvitation, listener: PairingListener, port: UInt16, supportsNearby: Bool,
                 webURL: URL? = nil, miniProgramPayload: String? = nil) {
        self.miniProgramPayload = miniProgramPayload
        self.webURL = webURL
        self.invitation = invitation
        self.listener = listener
        self.port = port
        self.supportsNearby = supportsNearby
    }

    /// Opens one expiring invitation on the selected channel. Only a relay uses the operator access key.
    /// Pass nearby for a BLE-published LAN offer so its public ID carries no endpoint.
    public static func start(
        route: BackupAccessRoute = .localNetwork, relayAccessKey: String = "", nearby: Bool = false
    ) async throws -> LANHost {
        try await start(identity: TLSIdentity.installation(), route: route,
                        relayAccessKey: relayAccessKey, relayTrustAnchor: nil, nearby: nearby)
    }

    static func start(
        identity: TLSIdentity, route: BackupAccessRoute,
        relayAccessKey: String = "", relayTrustAnchor: Data? = nil,
        resolveTailscale: @Sendable (String) async throws -> String = BackupAccessRoute.tailscaleAddress,
        tailscaleLoopbackTest: Bool = false, nearby: Bool = false
    ) async throws -> LANHost {
        var route = try route.validated()
        let bindAddress: NWEndpoint.Host?
        switch route {
        case .localNetwork: bindAddress = nil
        case .tailscale(let host):
            let address = try await resolveTailscale(host)
            guard BackupAccessRoute.isTailscaleIP(address) else { throw LANError.tailscaleUnavailable }
            // The invitation must identify the address actually bound, even with dual-stack MagicDNS.
            route = .tailscale(host: address)
            bindAddress = tailscaleLoopbackTest ? "127.0.0.1" : NWEndpoint.Host(address)
        case .relay: bindAddress = "127.0.0.1"
        }
        do {
            return try await start(identity: identity, route: route, bindAddress: bindAddress,
                                   relayAccessKey: relayAccessKey, relayTrustAnchor: relayTrustAnchor, nearby: nearby)
        } catch {
            if case .tailscale = route, (error as? NWError) == .posix(.EADDRNOTAVAIL) {
                #if os(iOS)
                // Userspace Tailnet transport can forward incoming TCP to IPv4 loopback.
                if bindAddress != "127.0.0.1" {
                    return try await start(identity: identity, route: route, bindAddress: "127.0.0.1",
                                           relayAccessKey: relayAccessKey, relayTrustAnchor: relayTrustAnchor)
                }
                #endif
                throw LANError.tailscaleUnavailable
            }
            throw error
        }
    }

    /// Serves the bundled browser client to one peer on a directly connected private IPv4 network.
    /// Use accept/cancel as for a native invitation. The listener closes on pairing or expiry.
    public static func startWeb() async throws -> LANHost {
        try await startWeb(identity: TLSIdentity.installation(), network: WebNetwork.local())
    }

    static func startWeb(identity: TLSIdentity, network: WebNetwork) async throws -> LANHost {
        let invitation = try LANInvitation.make(fingerprint: identity.fingerprint)
        let parameters = try LANWire.serverParameters(identity: identity.identity)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(network.address), port: .any)
        let socket = try NWListener(using: parameters)
        let web = try WebTransfer(network: network)
        let listener = PairingListener(invitation: invitation, listener: socket, web: web)
        do {
            let port = try await listener.listen(advertise: false)
            return LANHost(invitation: invitation, listener: listener, port: port, supportsNearby: false,
                           webURL: try web.url(for: invitation, port: port))
        } catch {
            await listener.cancel()
            throw error
        }
    }

    /// Creates a device TLS endpoint only accessible through the app's local Bluetooth bridge.
    public static func startBluetooth() async throws -> LANHost {
        try await startBluetooth(identity: TLSIdentity.installation())
    }

    static func startBluetooth(identity: TLSIdentity) async throws -> LANHost {
        try await start(identity: identity, route: .localNetwork, bindAddress: "127.0.0.1", relayAccessKey: "",
                        relayTrustAnchor: nil, bluetoothOnly: true)
    }

    public nonisolated func nearbyOffer(psm: UInt16) -> NearbyOffer {
        NearbyOffer(invitation: invitation, psm: psm)
    }

    /// Accepts the nearby hello variant only for this temporary, explicitly opened invitation.
    public func allowNearby() async {
        if supportsNearby { await listener.allowNearby() }
    }

    public var bluetoothEndpoint: NWEndpoint { loopbackEndpoint }

    /// Authorizes the exact loopback source opened by the current L2CAP bridge.
    public func authorizeBluetoothBridge(from source: NWEndpoint) async -> Bool {
        await listener.authorizeBluetoothBridge(from: source)
    }

    // The Bluetooth bridge and isolated tests use the loopback-only variant.
    static func start(identity: TLSIdentity, advertise: Bool) async throws -> LANHost {
        try await start(identity: identity, route: .localNetwork,
                        bindAddress: advertise ? nil : "127.0.0.1", relayAccessKey: "", relayTrustAnchor: nil)
    }

    private static func start(
        identity: TLSIdentity, route: BackupAccessRoute, bindAddress: NWEndpoint.Host?,
        relayAccessKey: String, relayTrustAnchor: Data?, bluetoothOnly: Bool = false, nearby: Bool = false
    ) async throws -> LANHost {
        let advertisesBonjour = bindAddress == nil
        let link = advertisesBonjour && !nearby ? await LANSubnet.current() : nil
        try Task.checkCancellation()
        let invitation = try LANInvitation.make(fingerprint: identity.fingerprint)
        let parameters = try LANWire.serverParameters(identity: identity.identity, advertisesBonjour: advertisesBonjour)
        if let bindAddress {
            parameters.requiredLocalEndpoint = .hostPort(host: bindAddress, port: .any)
        }
        if bluetoothOnly { parameters.requiredInterfaceType = .loopback }
        let socket = try NWListener(using: parameters)
        let listener = PairingListener(invitation: invitation, listener: socket,
                                       allowsClockCheck: route == .localNetwork, bluetoothOnly: bluetoothOnly)
        do {
            let port = try await listener.listen(advertise: advertisesBonjour, link: link)
            let invitation = await listener.invitation
            let destination: LANInvitation.Destination
            switch route {
            case .localNetwork:
                destination = .bonjour
            case .tailscale(let host):
                destination = .tailscale(host: host, port: port)
            case .relay(let host, let relayPort):
                let ticket = try LANInvitation.randomKey()
                guard let localPort = NWEndpoint.Port(rawValue: port) else { throw LANError.networkUnavailable }
                let localEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: localPort)
                try await listener.registerRelay(host: host, port: relayPort, ticket: ticket, accessKey: relayAccessKey,
                                                 localEndpoint: localEndpoint, trustAnchor: relayTrustAnchor)
                destination = .relay(host: host, port: relayPort, ticket: ticket)
            }
            var miniProgramPayload: String?
            #if os(macOS)
            if advertisesBonjour, !nearby, let network = try? WebNetwork.local() {
                miniProgramPayload = invitation.miniProgramCode(network: network, port: port)
            }
            #endif
            return LANHost(invitation: invitation.addressed(to: destination), listener: listener, port: port,
                           supportsNearby: route == .localNetwork, miniProgramPayload: miniProgramPayload)
        } catch {
            await listener.cancel()
            if case .tailscale = route, let error = error as? LANError, error == .networkUnavailable {
                throw LANError.tailscaleUnavailable
            }
            throw error
        }
    }

    var loopbackEndpoint: NWEndpoint {
        .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any)
    }

    public func accept() async throws -> LANSession { try await listener.accept() }
    public func cancel() async { await listener.cancel() }
}
