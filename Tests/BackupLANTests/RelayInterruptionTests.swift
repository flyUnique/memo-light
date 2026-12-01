#if os(macOS)
@testable import BackupLAN
import Foundation
import Testing

struct RelayInterruptionTests {
    /// A guest leaving the relay before device TLS must dismiss the host invitation.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEMOLIGHT_TEST_RELAY_PORT"] != nil))
    func guestDisconnectBeforePairingEndsWaitingHost() async throws {
        let environment = ProcessInfo.processInfo.environment
        let port = try #require(environment["MEMOLIGHT_TEST_RELAY_PORT"].flatMap(UInt16.init))
        let key = try #require(environment["MEMOLIGHT_RELAY_ACCESS_KEY"])
        let rootFile = try #require(environment["MEMOLIGHT_TEST_RELAY_CA"])
        let anchor = try Data(contentsOf: URL(fileURLWithPath: rootFile))
        let host = try await LANHost.start(direction: .iphoneToMac, identity: TLSIdentity.generate(),
                                           route: .relay(host: "localhost", port: port),
                                           relayAccessKey: key, relayTrustAnchor: anchor)
        let invitation = host.invitation
        guard case let .relay(server, port, ticket) = invitation.destination else {
            Issue.record("Expected a relay invitation")
            await host.cancel()
            return
        }
        let (guest, _) = try await RelayTunnel.join(server: server, port: port, room: invitation.id,
                                                    ticket: ticket, trustAnchor: anchor)
        guest.cancel()
        await #expect(throws: LANError.relayUnavailable) {
            _ = try await before(.seconds(3)) { try await host.accept() }
        }
        await host.cancel()
    }
}
#endif
