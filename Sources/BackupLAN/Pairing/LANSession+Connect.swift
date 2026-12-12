import Foundation
import Network

extension LANSession {
    /// Verifies the invitation's TLS pin and pairs with the advertised host.
    /// Once both peers are ready, either can offer a batch.
    public static func connect(invitation: LANInvitation) async throws -> LANSession {
        try await connect(invitation: invitation, relayTrustAnchor: nil)
    }

    /// Joins a public nearby offer. Both devices must display and validate the session's code before approval.
    public static func connect(nearby offer: NearbyOffer, loopback: NWEndpoint? = nil) async throws -> LANSession {
        let endpoint: NWEndpoint
        if offer.bluetoothPSM != nil {
            guard let loopback, case .hostPort(let host, let port) = loopback,
                  host == "127.0.0.1", port != .any else { throw LANError.invalidInvitation }
            endpoint = loopback
        } else {
            endpoint = .service(name: offer.serviceName, type: LANInvitation.serviceType, domain: "local.", interface: nil)
        }
        return try await connect(nearby: offer, endpoint: endpoint)
    }

    static func connect(nearby offer: NearbyOffer, endpoint: NWEndpoint) async throws -> LANSession {
        try offer.checkExpiry()
        let nonce = try LANInvitation.randomKey()
        let verificationCode = try offer.verificationCode(nonce: nonce)
        let parameters = LANWire.clientParameters(fingerprint: offer.fingerprint, endpoint: endpoint)
        let wire = LANWire(NWConnection(to: endpoint, using: parameters))
        do {
            try await before(LANWire.pairingTimeout) {
                try await wire.start()
                try offer.checkExpiry()
                try await wire.send(.nearbyHello(version: LANWire.version, nonce: nonce))
                try await wire.receiveControl().checkPairingAcceptance()
            }
            return await make(wire: wire, displayID: offer.advertisement.displayID, nearbyCode: verificationCode)
        } catch {
            wire.cancel()
            throw error
        }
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
        let parameters = LANWire.clientParameters(fingerprint: invitation.fingerprint, endpoint: endpoint)
        let wire = LANWire(NWConnection(to: endpoint, using: parameters))
        do {
            try await before(LANWire.pairingTimeout) {
                try await wire.start()
                try await wire.send(.hello(version: version, token: invitation.token))
                try await wire.receiveControl().checkPairingAcceptance()
            }
            return await make(wire: wire, displayID: invitation.nearbyDisplayID, tunnel: tunnel)
        } catch {
            wire.cancel()
            throw error
        }
    }
}

extension LANMessage {
    func checkPairingAcceptance() throws {
        switch self {
        case .accepted(let version):
            guard version == LANWire.version else { throw LANError.incompatibleVersion }
        case .incompatibleVersion: throw LANError.incompatibleVersion
        case .rejectedInvitation: throw LANError.authenticationFailed
        case .expiredInvitation: throw LANError.invitationExpired
        default: throw LANError.invalidMessage
        }
    }
}
