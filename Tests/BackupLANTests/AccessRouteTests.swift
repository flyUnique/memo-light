import BackupCore
@testable import BackupLAN
import Foundation
import Network
import Testing

struct AccessRouteTests {
    @Test(arguments: ["100.64.0.1", "100.127.255.254", "fd7a:115c:a1e0::2"])
    func directRoutesRoundTrip(host: String) throws {
        let invite = try LANInvitation.make(fingerprint: Data(repeating: 7, count: 32))
            .addressed(to: .tailscale(host: host, port: 42011))
        let decoded = try LANInvitation(qrPayload: invite.qrPayload)
        #expect(decoded == invite)
        #expect(decoded.accessRoute == .tailscale(host: host))
    }

    @Test func relayTicketAndPairingTokenRemainIndependent() throws {
        let ticket = try LANInvitation.randomKey()
        let invite = try LANInvitation.make(fingerprint: Data(repeating: 7, count: 32))
            .addressed(to: .relay(host: "relay.example.com", port: 443, ticket: ticket))
        #expect(ticket != invite.token)
        #expect(try LANInvitation(qrPayload: invite.qrPayload) == invite)
        #expect(invite.accessRoute == .relay(host: "relay.example.com", port: 443))
        #expect(throws: LANError.invalidInvitation) {
            try LANInvitation(qrPayload: String(invite.qrPayload.dropLast(10)))
        }
    }

    @Test(arguments: ["100.63.255.255", "100.128.0.0", "192.168.0.1", "::1",
                      "fd7a:115c:a1e1::1", "memolight.ts.net.example.org", "memolight.ts.net:443"])
    func directRouteRejectsOtherNetworks(host: String) {
        #expect(throws: LANError.invalidTailscaleAddress) { try BackupAccessRoute.tailscale(host: host).validated() }
    }

    @Test func validatesConfiguredAddressesAndInvitationFields() throws {
        #expect(try BackupAccessRoute.tailscale(host: " Mac.MyNet.TS.NET. ").validated() == .tailscale(host: "mac.mynet.ts.net"))
        #expect(try BackupAccessRoute.relay(host: "[2001:db8::1]", port: 7443).validated() == .relay(host: "2001:db8::1", port: 7443))
        for host in ["", "relay name", "https://server", "user@server", "a..example", "\u{0}evil", "127.0.0.1\u{0}evil", "0x7f000001", "123", "host:443", "9.999.99.99"] {
            #expect(throws: LANError.invalidRelayAddress) { try BackupAccessRoute.relay(host: host, port: 443).validated() }
        }
        let invite = try LANInvitation.make(fingerprint: Data(repeating: 0, count: 32))
            .addressed(to: .tailscale(host: "100.64.0.2", port: 443))
        for suffix in ["|tailscale|mac.example.ts.net|443", "|tailscale|127.0.0.1|443", "|tailscale|100.64.0.2|0", "|tailscale|100.64.0.2|65536",
                       "|relay|example.org|443", "|relay|example.org|443|bad", "|other|example.org|443"] {
            let corrupt = invite.qrPayload.replacingOccurrences(of: "|tailscale|100.64.0.2|443", with: suffix)
            #expect(throws: LANError.invalidInvitation) { try LANInvitation(qrPayload: corrupt) }
        }
        let expired = LANInvitation(token: invite.token, fingerprint: invite.fingerprint,
                                    expiresAt: Date().addingTimeInterval(-1), destination: invite.destination)
        #expect(throws: LANError.invitationExpired) { try LANInvitation(qrPayload: expired.qrPayload) }
    }

    #if os(macOS)
    @Test(arguments: BackupDirection.allCases)
    func directInvitationDialsItsBoundPortAndEnforcesApproval(direction: BackupDirection) async throws {
        // Both ends substitute loopback for the test tailnet address. Actual TLS, port and sessions are used.
        let resolve: @Sendable (String) async throws -> String = { name in
            guard name == "mac.test.ts.net" else { throw LANError.tailscaleUnavailable }
            return "fd7a:115c:a1e0::2"
        }
        let host = try await LANHost.start(direction: direction, identity: TLSIdentity.generate(),
                                           route: .tailscale(host: "mac.test.ts.net"), resolveTailscale: resolve, tailscaleLoopbackTest: true)
        let invitation = try LANInvitation(qrPayload: host.invitation.qrPayload)
        #expect(invitation.accessRoute == .tailscale(host: "fd7a:115c:a1e0::2"))
        let client = try await LANSession.connect(invitation: invitation, relayTrustAnchor: nil, tailscaleLoopbackTest: true)
        let mac = try await host.accept()
        #expect(mac.direction == direction)
        #expect(mac.isSender != client.isSender)
        let sender = mac.isSender ? mac : client
        let recipient = mac.isSender ? client : mac
        async let approval: Void = recipient.approve(receiver: DecliningLibrary(), onBatchOffer: { _ in false })
        try await sender.approve()
        try await approval
        #expect(try await sender.beginBatch(count: 1) == false)
        await #expect(throws: LANError.invitationUsed) { _ = try await host.accept() }
        await client.disconnect()
        await mac.waitForDisconnect()
    }
    #endif
}

#if os(macOS)
private struct DecliningLibrary: BackupReceiver {
    func probe(_ photo: PhotoDescriptor) async throws -> PhotoPresence { throw LANError.invalidBatch }
    func commit(_ photo: PhotoDescriptor, body: any PhotoBody) async throws -> PhotoCommit { throw LANError.invalidBatch }
}
#endif
