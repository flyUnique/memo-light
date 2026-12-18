@testable import BackupLAN
import Foundation
import Testing

struct NearbyPairingTests {
    @Test func sharedOfferAndProofContainNoInvitationToken() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Protocol/nearby-v1.json")
        let fixture = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let value = try #require(fixture["offer"] as? String)
        let encodedNonce = try #require(fixture["nonce"] as? String)
        let nonce = try #require(Data(base64Encoded: encodedNonce))
        let offer = try NearbyOffer(encoded: value)
        #expect(offer.encoded == value)
        #expect(offer.bluetoothPSM == 129)
        #expect(offer.advertisement.displayID == fixture["displayId"] as? String)
        #expect(offer.advertisement.name == fixture["advertisementName"] as? String)
        #expect(NearbyOffer.Advertisement(name: "ML001122B") == offer.advertisement)
        #expect(NearbyOffer.Advertisement(name: "ML001122L")?.isBluetooth == false)
        for unsupported in ["ML00112B", "ML001122R", "ML00112GB", "ML001122b", "ML001122B0"] {
            #expect(NearbyOffer.Advertisement(name: unsupported) == nil)
        }
        #expect(try offer.verificationCode(nonce: nonce) == fixture["code"] as? String)
        #expect(try offer.verificationCode(nonce: Data(repeating: 0, count: 32)) != fixture["code"] as? String)
        #expect(throws: LANError.invalidInvitation) { _ = try offer.verificationCode(nonce: Data()) }
        #expect(throws: LANError.invalidInvitation) { _ = try LANInvitation(qrPayload: value) }
        #expect(throws: LANError.invalidInvitation) { _ = try NearbyOffer(encoded: value + "|extra") }

        let hello = try #require(fixture["hello"] as? [String: Any])
        let expected = try JSONSerialization.data(withJSONObject: hello, options: [.sortedKeys, .withoutEscapingSlashes])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        #expect(try encoder.encode(LANMessage.nearbyHello(version: 3, nonce: nonce)) == expected)
    }

    #if os(macOS)
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MEMOLIGHT_TEST_BONJOUR"] == "1"))
    func nearbyLANUsesRandomServiceIDAndBonjour() async throws {
        let host = try await LANHost.start(identity: TLSIdentity.generate(), route: .localNetwork, nearby: true)
        await host.allowNearby()
        let offer = host.nearbyOffer(psm: 0)
        #expect(offer.id.uuid.6 >> 4 == 4)
        #expect(host.miniProgramPayload == nil)
        let client = try await LANSession.connect(nearby: offer)
        let server = try await host.accept()
        #expect(client.nearbyVerificationCode != nil && client.nearbyVerificationCode == server.nearbyVerificationCode)
        await client.disconnect()
        await server.waitForDisconnect()
    }

    @Test func bluetoothOnlyListenerDoesNotAdmitAnUnboundLoopbackCandidate() async throws {
        let host = try await LANHost.startBluetooth(identity: TLSIdentity.generate())
        await host.allowNearby()
        let offer = host.nearbyOffer(psm: 129)
        let endpoint = await host.loopbackEndpoint
        await #expect(throws: LANError.timedOut) {
            _ = try await before(.milliseconds(400)) {
                try await LANSession.connect(nearby: offer, loopback: endpoint)
            }
        }
        await host.cancel()
    }

    @Test func nearbyMustBeEnabledAndBothPeersGetTheSameProof() async throws {
        let host = try await LANHost.start(identity: TLSIdentity.generate(), advertise: false)
        let offer = host.nearbyOffer(psm: 129)
        let endpoint = await host.loopbackEndpoint
        await #expect(throws: LANError.authenticationFailed) {
            _ = try await LANSession.connect(nearby: offer, loopback: endpoint)
        }
        await host.allowNearby()
        async let server = host.accept()
        let phone = try await LANSession.connect(nearby: offer, loopback: endpoint)
        let mac = try await server
        #expect(phone.nearbyVerificationCode != nil)
        #expect(phone.nearbyVerificationCode == mac.nearbyVerificationCode)
        await phone.disconnect()
        await mac.waitForDisconnect()
    }
    #endif
}
