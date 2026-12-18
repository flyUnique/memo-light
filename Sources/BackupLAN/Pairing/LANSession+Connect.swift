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

    static func connect(
        nearby offer: NearbyOffer, endpoint: NWEndpoint, now: @escaping @Sendable () -> Date = { Date() }
    ) async throws -> LANSession {
        try LANInvitation.checkLocalCandidate(offer.expiresAt)
        let nonce = try LANInvitation.randomKey()
        let verificationCode = try offer.verificationCode(nonce: nonce)
        let wire = try await before(LANWire.pairingTimeout) {
            let wire = try await dial(endpoint, fingerprint: offer.fingerprint)
            do {
                try await checkClock(wire: wire, id: offer.id, expiresAt: offer.expiresAt, local: true, now: now())
                try await wire.send(.nearbyHello(version: LANWire.version, nonce: nonce))
                try await wire.receiveControl().checkPairingAcceptance()
                return wire
            } catch {
                wire.cancel()
                throw error
            }
        }
        return await make(wire: wire, displayID: offer.advertisement.displayID, nearbyCode: verificationCode)
    }

    static func connect(
        invitation: LANInvitation, relayTrustAnchor: Data?,
        tailscaleLoopbackTest: Bool = false
    ) async throws -> LANSession {
        try invitation.checkJoinExpiry()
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
        invitation: LANInvitation, endpoint: NWEndpoint, version: Int = LANWire.version, tunnel: RelayTunnel? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) async throws -> LANSession {
        try invitation.checkJoinExpiry()
        let wire = try await before(LANWire.pairingTimeout) {
            let wire = try await LANSubnet.connect(id: invitation.id, service: endpoint) { target, interface in
                try await dial(target, fingerprint: invitation.fingerprint, interface: interface)
            }
            do {
                try await checkClock(wire: wire, id: invitation.id, expiresAt: invitation.expiresAt,
                                     local: invitation.destination == .bonjour, now: now())
                try await wire.send(.hello(version: version, token: invitation.token))
                try await wire.receiveControl().checkPairingAcceptance()
                return wire
            } catch {
                wire.cancel()
                throw error
            }
        }
        return await make(wire: wire, displayID: invitation.nearbyDisplayID, tunnel: tunnel)
    }

    private static func dial(_ endpoint: NWEndpoint, fingerprint: Data, interface: NWInterface? = nil) async throws -> LANWire {
        try Task.checkCancellation()
        let parameters = LANWire.clientParameters(fingerprint: fingerprint, endpoint: endpoint)
        if let interface { parameters.requiredInterface = interface }
        let wire = LANWire(NWConnection(to: endpoint, using: parameters))
        do {
            try await wire.start()
            try Task.checkCancellation()
            return wire
        } catch {
            wire.cancel()
            throw error
        }
    }

    /// Runs on a pinned TLS connection only, before disclosing a credential or nearby nonce.
    private static func checkClock(wire: LANWire, id: UUID, expiresAt: Date, local: Bool, now: Date) async throws {
        try Task.checkCancellation()
        guard expiresAt <= now else { return }
        guard local else { throw LANError.invitationExpired }
        try LANInvitation.checkLocalCandidate(expiresAt, now: now)
        let key = id.uuidString.lowercased()
        let expiry = Int64(expiresAt.timeIntervalSince1970)
        let reply: LANMessage
        do {
            try await wire.send(.checkInvitation(version: LANWire.version, id: key, expiresAt: expiry))
            reply = try await wire.receiveControl(headerTimeout: .seconds(5))
        } catch {
            try Task.checkCancellation()
            // Legacy hosts may close or reject the optional request.
            throw LANError.clockMismatch
        }
        try Task.checkCancellation()
        if case .expiredInvitation = reply { throw LANError.invitationExpired }
        guard case .invitationCurrent(key, expiry) = reply else { throw LANError.clockMismatch }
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
