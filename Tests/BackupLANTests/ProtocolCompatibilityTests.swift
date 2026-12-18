import BackupCore
@testable import BackupLAN
import Foundation
import Testing

struct ProtocolCompatibilityTests {
    @Test
    func sharedClientFixturesMatchTheSwiftProtocol() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Protocol/v3.json")
        let bytes = try Data(contentsOf: file)
        let fixture = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let payload = try #require(fixture["invitation"] as? String)
        let invitation = try LANInvitation(qrPayload: payload)
        #expect(invitation.serviceName == fixture["service"] as? String)
        let controls = try #require(fixture["messages"] as? [[String: Any]])
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        for control in controls {
            let json = try JSONSerialization.data(withJSONObject: control, options: .sortedKeys)
            let decoded = try JSONDecoder().decode(LANMessage.self, from: json)
            #expect(try encoder.encode(decoded) == json)
        }
    }

    @Test
    func identityFailureShowsStableMessageAndKeepsDiagnosticContext() {
        let error = LANError.identityUnavailable("Identity storage diagnostic")
        #expect(error.localizedDescription == "无法读取或创建本机配对身份，请检查应用存储后重试。")
        guard case .identityUnavailable(let diagnostic) = error else {
            Issue.record("Expected the identity error to preserve its diagnostic context")
            return
        }
        #expect(diagnostic == "Identity storage diagnostic")
    }

    @Test
    func qrPayloadV1RetainsFieldOrderAndEncoding() throws {
        let id = try #require(UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF"))
        let invitation = LANInvitation(
            id: id,
            token: Data(repeating: 1, count: 32),
            fingerprint: Data(repeating: 2, count: 32),
            expiresAt: Date(timeIntervalSince1970: 4_102_444_800)
        )
        let payload = "memolight-backup:1:00112233-4455-6677-8899-AABBCCDDEEFF:"
            + "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=:"
            + "AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI=:4102444800"
        let network = try #require(WebNetwork(address: "192.168.1.10", mask: "255.255.255.0"))
        let alternate = try #require(invitation.miniProgramCode(network: network, port: 52001))
        #expect(alternate == "memolight-wx:1:192.168.1.10:52001:\(payload)")
        #expect(invitation.miniProgramCode(network: .loopback, port: 52001) == nil)
        #expect(invitation.miniProgramCode(network: network, port: 443) == nil)
        #expect(throws: LANError.invalidInvitation) { try LANInvitation(qrPayload: alternate) }
        #expect(invitation.qrPayload == payload)
        #expect(try LANInvitation(qrPayload: payload) == invitation)
    }

    @Test(arguments: [
        #"{"incompatibleVersion":{}}"#,
        #"{"accepted":{"version":2,"direction":"iphoneToMac"}}"#
    ])
    func newClientRejectsLegacyHostDuringHandshake(reply: String) throws {
        let legacyReply = try JSONDecoder().decode(LANMessage.self, from: Data(reply.utf8))
        #expect(throws: LANError.incompatibleVersion) { try legacyReply.checkPairingAcceptance() }
    }

    @Test(arguments: [
        #"{"checkInvitation":{"expiresAt":4102444800,"id":"00112233-4455-6677-8899-aabbccddeeff","version":3}}"#,
        #"{"invitationCurrent":{"expiresAt":4102444800,"id":"00112233-4455-6677-8899-aabbccddeeff"}}"#,
        #"{"ready":{"bodyWindow":196608,"commitWindow":4,"requiresBatch":true}}"#,
        #"{"bodyReceived":{"id":"00112233-4455-6677-8899-AABBCCDDEEFF","offset":393216}}"#
    ])
    func optionalV3ControlsRoundTrip(json: String) throws {
        let fixture = Data(json.utf8)
        let decoded = try JSONDecoder().decode(LANMessage.self, from: fixture)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(try encoder.encode(decoded) == fixture)
    }

    @Test
    func wireV3PairsWithoutDirectionAndRetainsPhotoFraming() throws {
        let id = try #require(UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF"))
        let digest = String(repeating: "a", count: 64)
        let photo = PhotoDescriptor(digest: digest, byteCount: 4, displayName: "fixture.png")
        let fixtures: [(LANMessage, String)] = [
            (.accepted(version: 3), #"{"accepted":{"version":3}}"#),
            (.batchBusy(id: id), #"{"batchBusy":{"id":"00112233-4455-6677-8899-AABBCCDDEEFF"}}"#),
            (.ready(requiresBatch: true), #"{"ready":{"requiresBatch":true}}"#),
            (.ready(requiresBatch: true, commitWindow: 4), #"{"ready":{"commitWindow":4,"requiresBatch":true}}"#),
            (.offerBatch(id: id, total: 3), #"{"offerBatch":{"id":"00112233-4455-6677-8899-AABBCCDDEEFF","total":3}}"#),
            (.commit(id: id, photo: photo), #"{"commit":{"id":"00112233-4455-6677-8899-AABBCCDDEEFF","photo":{"byteCount":4,"digest":"\#(digest)","displayName":"fixture.png"}}}"#)
        ]
        #expect(LANWire.version == 3)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        for (message, json) in fixtures {
            let fixture = Data(json.utf8)
            #expect(try encoder.encode(message) == fixture)
            let decoded = try JSONDecoder().decode(LANMessage.self, from: fixture)
            #expect(try encoder.encode(decoded) == fixture)
        }
    }
}
