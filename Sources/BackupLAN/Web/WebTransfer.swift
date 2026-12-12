import CryptoKit
import Foundation

/// One static page and one same-origin WebSocket upgrade. No paths map to the user's filesystem.
struct WebTransfer: Sendable {
    let network: WebNetwork
    private let page: Data
    private let scriptHash: String

    // Only immutable bundle bytes are shared. Each invitation keeps its own address and credential.
    private static let resources = Result<(Data, String), any Error> {
        guard let file = Bundle.module.url(forResource: "index", withExtension: "html") else {
            throw LANError.networkUnavailable
        }
        let html = try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: "\r\n", with: "\n")
        guard let start = html.range(of: "<script>")?.upperBound,
              let end = html[start...].range(of: "</script>")?.lowerBound else { throw LANError.networkUnavailable }
        let hash = Data(SHA256.hash(data: Data(html[start..<end].utf8))).base64EncodedString()
        return (Data(html.utf8), hash)
    }

    init(network: WebNetwork) throws {
        self.network = network
        (page, scriptHash) = try Self.resources.get()
    }

    private func authority(_ port: UInt16) -> String { "\(network.address):\(port)" }

    func url(for invitation: LANInvitation, port: UInt16) throws -> URL {
        let token = invitation.token.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let fragment = "\(invitation.id.uuidString).\(token).\(invitation.fingerprintHex)"
        guard let url = URL(string: "https://\(authority(port))/#\(fragment)") else { throw LANError.invalidInvitation }
        return url
    }

    func upgrade(_ wire: LANWire, port: UInt16) async throws -> Bool {
        let limit = 8 * 1024
        let marker = Data("\r\n\r\n".utf8)
        var data = Data()
        while data.count < limit {
            let offset = max(0, data.count - 3)
            data.append(try await wire.readNetwork(minimum: 1, maximum: limit - data.count))
            if data.range(of: marker, in: offset..<data.count) != nil { break }
        }
        let host = authority(port)
        switch try WebRequest(data, authority: host) {
        case .page:
            let policy = "default-src 'none'; script-src 'sha256-\(scriptHash)'; style-src 'unsafe-inline'; img-src blob:; " +
                "worker-src blob:; connect-src 'self' wss://\(host); frame-ancestors 'none'; base-uri 'none'; form-action 'none'"
            let headers = [
                "HTTP/1.1 200 OK", "Content-Type: text/html; charset=utf-8", "Content-Length: \(page.count)",
                "Content-Security-Policy: \(policy)", "X-Content-Type-Options: nosniff", "Referrer-Policy: no-referrer",
                "Cache-Control: no-store", "Connection: close", "", ""
            ]
            try await wire.sendRaw(Data(headers.joined(separator: "\r\n").utf8) + page, final: true)
            return false
        case .upgrade(let accept):
            let headers = ["HTTP/1.1 101 Switching Protocols", "Upgrade: websocket",
                           "Connection: Upgrade", "Sec-WebSocket-Accept: \(accept)", "", ""]
            try await wire.sendRaw(Data(headers.joined(separator: "\r\n").utf8))
            return true
        }
    }
}

enum WebRequest: Equatable {
    case page
    case upgrade(String)

    init(_ bytes: Data, authority: String) throws {
        guard let request = String(data: bytes, encoding: .utf8), request.hasSuffix("\r\n\r\n") else {
            throw LANError.invalidMessage
        }
        let lines = request.components(separatedBy: "\r\n").dropLast(2)
        var headers = [String: String]()
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw LANError.invalidMessage }
            let key = line[..<colon].lowercased()
            guard !key.isEmpty, key.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                  headers[key] == nil, !line.contains("\n"), !line.contains("\r") else { throw LANError.invalidMessage }
            headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard headers["host"] == authority, headers["transfer-encoding"] == nil,
              headers["content-length"] == nil || headers["content-length"] == "0" else { throw LANError.invalidMessage }
        if lines.first == "GET / HTTP/1.1", headers["upgrade"] == nil {
            self = .page
            return
        }
        guard lines.first == "GET /session HTTP/1.1", headers["origin"] == "https://" + authority,
              headers["upgrade"]?.lowercased() == "websocket", headers["sec-websocket-version"] == "13",
              headers["connection"]?.lowercased().split(separator: ",").contains(where: {
                  $0.trimmingCharacters(in: .whitespaces) == "upgrade"
              }) == true,
              let key = headers["sec-websocket-key"], let nonce = Data(base64Encoded: key),
              nonce.count == 16, nonce.base64EncodedString() == key else {
            throw LANError.invalidMessage
        }
        // RFC 6455 uses SHA-1 only for this public handshake response, never for trust or photo integrity.
        let seed = Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
        self = .upgrade(Data(Insecure.SHA1.hash(data: seed)).base64EncodedString())
    }
}
