#if os(macOS)
import BackupCore
@testable import BackupLAN
import Foundation
import Network
import Testing

struct WebTransferTests {
    @Test func recoveryAdviceDistinguishesBrowserStorageFromBackupLibrary() {
        let failure = LANItemFailure(BackupError.storage("full"))
        #expect(failure.receiverError(webSocket: true).errorDescription?.contains("清空暂存") == true)
        #expect(failure.receiverError(webSocket: false) == failure.error)
        let badFormat = LANItemFailure(BackupError.unsupportedFormat)
        #expect(badFormat.receiverError(webSocket: true) == .unsupportedFormat)
    }

    @Test func unmaskPreservesAllTailLengthsAndNonzeroDataIndices() {
        let mask = Data([255, 7, 93, 128])
        for count in Array(0...32) + [125, 126, 65535, 65536, 65541] {
            let original = Data((0..<count).map { UInt8(truncatingIfNeeded: $0) })
            let encoded = Data(original.enumerated().map { $0.element ^ mask[$0.offset % 4] })
            var packet = (Data([0]) + mask + encoded).dropFirst()
            LANWire.unmask(&packet)
            #expect(packet == original)
        }
    }

    @Test func webInvitationStaysOnTheSelectedLAN() throws {
        let local = try #require(WebNetwork(address: "192.168.9.1", mask: "255.255.255.0"))
        #expect(local.permits(.hostPort(host: "192.168.9.254", port: 81)))
        #expect(!local.permits(.hostPort(host: "192.168.10.1", port: 81)))
        #expect(!local.permits(.hostPort(host: "127.0.0.1", port: 81)))
        for ip in ["0.0.0.0", "100.64.10.1", "192.169.0.1", "172.32.0.1", "8.8.8.8", "127.0.0.1"] {
            #expect(WebNetwork(address: ip, mask: "255.255.0.0") == nil)
        }
        #expect(WebNetwork(address: "10.0.0.5", mask: "0.0.0.0") == nil)
    }

    @Test func webUpgradeRequiresOurOriginAndAuthority() throws {
        let headers = "GET /session HTTP/1.1\r\nHost: 10.1.2.3:4567\r\nOrigin: https://10.1.2.3:4567\r\n" +
            "Upgrade: websocket\r\nConnection: keep-alive, Upgrade\r\nSec-WebSocket-Version: 13\r\n" +
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
        let authority = "10.1.2.3:4567"
        let request = try WebRequest(Data(headers.utf8), authority: authority)
        #expect(request == .upgrade("s3pPLMBiTxaQ9kYGzzhZRbK+xOo="))
        for bad in [
            headers.replacingOccurrences(of: "https://10.1.2.3", with: "https://other.example"),
            headers.replacingOccurrences(of: "Host: 10.1.2.3", with: "Host: other.example"),
            headers.replacingOccurrences(of: "GET /session", with: "GET /session?token=test"),
            headers.replacingOccurrences(of: "Origin:", with: "Other:"),
            headers.replacingOccurrences(of: "Host:", with: "Host: 10.1.2.3:4567\r\nHost:"),
            headers.replacingOccurrences(of: "Upgrade:", with: "Transfer-Encoding: chunked\r\nUpgrade:"),
            headers + "extra"
        ] {
            #expect(throws: (any Error).self) { try WebRequest(Data(bad.utf8), authority: authority) }
        }
    }

    @Test func servingPageDoesNotExposeOrConsumeInvitation() async throws {
        let host = try await LANHost.startWeb(identity: TLSIdentity.generate(), network: .loopback)
        let link = try #require(host.webURL)
        #expect(link.scheme == "https")
        #expect(link.host == "127.0.0.1")
        #expect(link.path == "/" && link.query == nil)
        let fields = try #require(link.fragment).split(separator: ".")
        try #require(fields.count == 3)
        #expect(UUID(uuidString: String(fields[0])) == host.invitation.id)
        #expect(fields[1].count == 43)
        #expect(fields[2] == host.invitation.fingerprintHex)
        let port = try #require(link.port)
        for _ in 0..<2 {
            let wire = try await Self.connect(host)
            defer { wire.cancel() }
            try await wire.sendRaw(Data("GET / HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n".utf8))
            var response = Data()
            while let block = try? await wire.readNetwork(minimum: 1, maximum: 65536) {
                response.append(block)
            }
            let page = String(decoding: response, as: UTF8.self)
            #expect(page.hasPrefix("HTTP/1.1 200 OK"))
            #expect(page.contains("Cache-Control: no-store"))
            let headers = page.components(separatedBy: "\r\n").prefix { !$0.isEmpty }
            let policy = try #require(headers.first { $0.hasPrefix("Content-Security-Policy: ") })
            #expect(policy.contains("default-src 'none';"))
            #expect(policy.contains("; img-src blob:;"))
            #expect(page.contains("光影拾记"))
            #expect(!page.contains(fields[1]))
        }
        await host.cancel()
        await #expect(throws: CancellationError.self) { try await host.accept() }
    }

    @Test func onlyOneAuthenticatedWebSocketConsumesAnInvitation() async throws {
        let host = try await LANHost.startWeb(identity: TLSIdentity.generate(), network: .loopback)
        for malformed in [Data([0x82, 0x01, 0]), Data([0x82, 0xff, 0, 0, 0, 0, 0, 1, 0, 6]),
                          Data([0x81, 0x80, 0, 0, 0, 0]), Data([0x88, 0x81, 0, 0, 0, 0, 1])] {
            let wire = try await Self.upgrade(host)
            defer { wire.cancel() }
            try await wire.sendRaw(malformed)
            await #expect(throws: BackupError.disconnected) {
                try await before(.seconds(2)) { try await wire.readExactly(1) }
            }
        }

        let wrong = try await Self.upgrade(host)
        defer { wrong.cancel() }
        try await Self.hello(wrong, token: Data(repeating: 7, count: 32))
        let rejection = try await Self.reply(wrong)
        guard case .rejectedInvitation = rejection else {
            Issue.record("The WebSocket upgrade must not bypass the pairing credential")
            return
        }
        let valid = try await Self.upgrade(host)
        defer { valid.cancel() }
        try await Self.hello(valid, token: host.invitation.token)
        guard case .accepted(version: 3) = try await Self.reply(valid) else {
            Issue.record("A bad candidate should not consume the valid invitation")
            return
        }
        let session = try await before(.seconds(2)) { try await host.accept() }
        #expect(session.displayID == host.invitation.nearbyDisplayID)
        await #expect(throws: LANError.invitationUsed) { try await host.accept() }
        await session.disconnect()
    }

    private static func upgrade(_ host: LANHost) async throws -> LANWire {
        let wire = try await connect(host)
        let port = try #require(host.webURL?.port)
        let authority = "127.0.0.1:\(port)"
        let headers = "GET /session HTTP/1.1\r\nHost: \(authority)\r\nOrigin: https://\(authority)\r\n" +
            "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n" +
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"
        try await wire.sendRaw(Data(headers.utf8))
        let response = try await before(.seconds(2)) {
            var data = Data()
            while data.count < 2048 && !data.suffix(4).elementsEqual([13, 10, 13, 10]) {
                data.append(try await wire.readNetwork(minimum: 1, maximum: 2048))
            }
            return String(decoding: data, as: UTF8.self)
        }
        try #require(response.hasPrefix("HTTP/1.1 101 "))
        return wire
    }

    private static func hello(_ wire: LANWire, token: Data) async throws {
        let control = try JSONEncoder().encode(LANMessage.hello(version: 3, token: token))
        let data = Data([1, 0, 0, 0, UInt8(control.count)]) + control
        func masked(_ opcode: UInt8, _ payload: Data) -> Data {
            let key: [UInt8] = [1, 2, 3, 4]
            return Data([opcode, 0x80 | UInt8(payload.count)] + key) +
                Data(payload.enumerated().map { $0.element ^ key[$0.offset % 4] })
        }
        let packet = masked(2, data.prefix(3)) + masked(0x89, Data([42])) + masked(0x80, data.dropFirst(3))
        try await wire.sendRaw(packet)
        let pong = try await before(.seconds(2)) { try await wire.readExactly(3) }
        #expect(pong == Data([0x8a, 1, 42]))
    }

    private static func reply(_ wire: LANWire) async throws -> LANMessage {
        try await before(.seconds(2)) {
            let header = try await wire.readExactly(2)
            try #require(header[0] == 0x82 && (6...125).contains(header[1]))
            let message = try await wire.readExactly(Int(header[1]))
            return try JSONDecoder().decode(LANMessage.self, from: message.dropFirst(5))
        }
    }

    private static func connect(_ host: LANHost) async throws -> LANWire {
        let parameters = LANWire.clientParameters(fingerprint: host.invitation.fingerprint)
        let wire = LANWire(NWConnection(to: await host.loopbackEndpoint, using: parameters))
        try await before(.seconds(5)) { try await wire.start() }
        return wire
    }
}
#endif
