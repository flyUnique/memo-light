#if os(macOS)
import BackupCore
import Foundation
import Network

public actor LANHost {
    public nonisolated let invitation: LANInvitation
    private let listener: PairingListener
    private let port: UInt16

    private init(invitation: LANInvitation, listener: PairingListener, port: UInt16) {
        self.invitation = invitation
        self.listener = listener
        self.port = port
    }

    public static func start(direction: BackupDirection) async throws -> LANHost {
        try await start(direction: direction, route: .localNetwork)
    }

    /// Opens one expiring invitation on the selected channel. Only a relay uses the operator access key.
    public static func start(
        direction: BackupDirection, route: BackupAccessRoute, relayAccessKey: String = ""
    ) async throws -> LANHost {
        try await start(direction: direction, identity: TLSIdentity.installation(), route: route,
                        relayAccessKey: relayAccessKey, relayTrustAnchor: nil)
    }

    static func start(
        direction: BackupDirection, identity: TLSIdentity, route: BackupAccessRoute,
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
        return try await start(direction: direction, identity: identity, route: route, bindAddress: bindAddress,
                               relayAccessKey: relayAccessKey, relayTrustAnchor: relayTrustAnchor)
    }

    // Compatibility for local protocol tests that bind an isolated loopback listener.
    static func start(direction: BackupDirection, identity: TLSIdentity, advertise: Bool) async throws -> LANHost {
        try await start(direction: direction, identity: identity, route: .localNetwork,
                        bindAddress: advertise ? nil : "127.0.0.1", relayAccessKey: "", relayTrustAnchor: nil)
    }

    private static func start(
        direction: BackupDirection, identity: TLSIdentity, route: BackupAccessRoute, bindAddress: NWEndpoint.Host?,
        relayAccessKey: String, relayTrustAnchor: Data?
    ) async throws -> LANHost {
        let invitation = try LANInvitation.make(fingerprint: identity.fingerprint)
        let parameters = try LANWire.serverParameters(identity: identity.identity)
        if let bindAddress {
            parameters.requiredLocalEndpoint = .hostPort(host: bindAddress, port: .any)
        }
        let socket = try NWListener(using: parameters)
        if bindAddress == nil {
            socket.service = NWListener.Service(name: invitation.serviceName, type: LANInvitation.serviceType, domain: "local.")
        }
        let listener = PairingListener(invitation: invitation, listener: socket, direction: direction)
        do {
            let port = try await listener.listen(advertise: bindAddress == nil)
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
            return LANHost(invitation: invitation.addressed(to: destination), listener: listener, port: port)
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
#endif
