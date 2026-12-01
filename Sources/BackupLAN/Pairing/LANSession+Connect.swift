import Network

extension LANSession {
    /// Verifies the invitation's TLS pin and pairs with its advertised Mac.
    /// Both devices must approve the direction before either can transfer a batch.
    public static func connect(invitation: LANInvitation) async throws -> LANSession {
        let endpoint = NWEndpoint.service(
            name: invitation.serviceName, type: LANInvitation.serviceType, domain: "local.", interface: nil
        )
        return try await connect(invitation: invitation, endpoint: endpoint)
    }

    static func connect(
        invitation: LANInvitation, endpoint: NWEndpoint, version: Int = LANWire.version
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
            return await make(wire: wire, direction: direction, isMac: false)
        } catch {
            wire.cancel()
            throw error
        }
    }
}
