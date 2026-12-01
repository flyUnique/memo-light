import Foundation
import Network

extension LANSession {
    /// Verifies the invitation's TLS pin and pairs with its advertised Mac.
    /// Both devices must approve the direction before either can transfer a batch.
    public static func connect(invitation: LANInvitation) async throws -> LANSession {
        try await connect(invitation: invitation, relayTrustAnchor: nil)
    }

    static func connect(
        invitation: LANInvitation, relayTrustAnchor: Data?,
        tailscaleLoopbackTest: Bool = false
    ) async throws -> LANSession {
        try invitation.checkExpiry()
        let endpoint: NWEndpoint
        let tunnel: RelayTunnel?
        switch invitation.destination {
        case .bonjour:
            endpoint = .service(name: invitation.serviceName, type: LANInvitation.serviceType, domain: "local.", interface: nil)
            tunnel = nil
        case .tailscale(let host, let port):
            guard let port = NWEndpoint.Port(rawValue: port) else { throw LANError.invalidInvitation }
            endpoint = .hostPort(host: tailscaleLoopbackTest ? "127.0.0.1" : NWEndpoint.Host(host), port: port)
            tunnel = nil
        case .relay(let host, let port, let ticket):
            (tunnel, endpoint) = try await RelayTunnel.join(server: host, port: port, room: invitation.id,
                                                           ticket: ticket, trustAnchor: relayTrustAnchor)
        }
        do {
            try Task.checkCancellation()
            return try await connect(invitation: invitation, endpoint: endpoint, tunnel: tunnel)
        } catch {
            tunnel?.cancel()
            throw error
        }
    }

    static func connect(
        invitation: LANInvitation, endpoint: NWEndpoint, version: Int = LANWire.version, tunnel: RelayTunnel? = nil
    ) async throws -> LANSession {
        try invitation.checkExpiry()
        let wire = LANWire(NWConnection(to: endpoint, using: LANWire.clientParameters(fingerprint: invitation.fingerprint)))
        do {
            let direction = try await before(LANWire.pairingTimeout) {
                try await wire.start()
                try await wire.send(.hello(version: version, token: invitation.token))
                switch try await wire.receiveControl() {
                case .accepted(let peerVersion, let direction):
                    guard peerVersion == LANWire.version else { throw LANError.incompatibleVersion }
                    return direction
                case .incompatibleVersion: throw LANError.incompatibleVersion
                case .rejectedInvitation: throw LANError.authenticationFailed
                case .expiredInvitation: throw LANError.invitationExpired
                default: throw LANError.invalidMessage
                }
            }
            return await make(wire: wire, direction: direction, isMac: false, tunnel: tunnel)
        } catch {
            wire.cancel()
            throw error
        }
    }
}
