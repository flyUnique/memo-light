import BackupCore
import Foundation
import Network

public actor LANHost {
    public nonisolated let invitation: LANInvitation
    private let listener: PairingListener
    private let port: UInt16
    private let supportsNearby: Bool

    private init(invitation: LANInvitation, listener: PairingListener, port: UInt16, supportsNearby: Bool) {
        self.invitation = invitation
        self.listener = listener
        self.port = port
        self.supportsNearby = supportsNearby
    }

    /// Opens one expiring invitation on the selected channel. Only a relay uses the operator access key.
    public static func start(
        route: BackupAccessRoute = .localNetwork, relayAccessKey: String = ""
    ) async throws -> LANHost {
        try await start(identity: TLSIdentity.installation(), route: route,
                        relayAccessKey: relayAccessKey, relayTrustAnchor: nil)
    }

    static func start(
        identity: TLSIdentity, route: BackupAccessRoute,
        relayAccessKey: String = "", relayTrustAnchor: Data? = nil,
        resolveTailscale: @Sendable (String) async throws -> String = BackupAccessRoute.tailscaleAddress,
        tailscaleLoopbackTest: Bool = false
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
                                   relayAccessKey: relayAccessKey, relayTrustAnchor: relayTrustAnchor)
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
        relayAccessKey: String, relayTrustAnchor: Data?, bluetoothOnly: Bool = false
    ) async throws -> LANHost {
        let invitation = try LANInvitation.make(fingerprint: identity.fingerprint)
        let advertisesBonjour = bindAddress == nil
        let parameters = try LANWire.serverParameters(identity: identity.identity, advertisesBonjour: advertisesBonjour)
        if let bindAddress {
            parameters.requiredLocalEndpoint = .hostPort(host: bindAddress, port: .any)
        }
        if bluetoothOnly { parameters.requiredInterfaceType = .loopback }
        let socket = try NWListener(using: parameters)
        if advertisesBonjour {
            socket.service = NWListener.Service(name: invitation.serviceName, type: LANInvitation.serviceType, domain: "local.")
        }
        let listener = PairingListener(invitation: invitation, listener: socket, bluetoothOnly: bluetoothOnly)
        do {
            let port = try await listener.listen(advertise: advertisesBonjour)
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
            return LANHost(invitation: invitation.addressed(to: destination), listener: listener, port: port,
                           supportsNearby: route == .localNetwork)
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
