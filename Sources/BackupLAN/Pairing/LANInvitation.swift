import Foundation
import Security

public struct LANInvitation: Equatable, Sendable {
    public static let serviceType = "_memolight._tcp"
    public static let lifetime: TimeInterval = 120
    private static let localPrefix = "memolight-backup:1:"
    private static let routedPrefix = "memolight-backup:2:"
    let id: UUID
    let token: Data
    let fingerprint: Data
    /// SHA-256 of the host certificate, for comparison with the browser's certificate details.
    public var fingerprintHex: String { fingerprint.map { String(format: "%02x", $0) }.joined() }
    public let expiresAt: Date
    public var nearbyDisplayID: String { NearbyOffer.shortID(for: id) }

    enum Destination: Equatable, Sendable {
        case bonjour
        case tailscale(host: String, port: UInt16)
        case relay(host: String, port: UInt16, ticket: Data)
    }
    let destination: Destination

    public var accessRoute: BackupAccessRoute {
        switch destination {
        case .bonjour: .localNetwork
        case .tailscale(let host, _): .tailscale(host: host)
        case .relay(let host, let port, _): .relay(host: host, port: port)
        }
    }
    var serviceName: String { "Memolight-\(id.uuidString.lowercased())" }

    init(id: UUID = UUID(), token: Data, fingerprint: Data, expiresAt: Date, destination: Destination = .bonjour) {
        self.id = id
        self.token = token
        self.fingerprint = fingerprint
        self.expiresAt = Date(timeIntervalSince1970: expiresAt.timeIntervalSince1970.rounded(.down))
        self.destination = destination
    }

    public init(qrPayload: String) throws {
        try self.init(decoding: qrPayload)
        try checkExpiry()
    }

    /// Decodes an invitation for a pinned connection. Only a local host may resolve clock skew.
    public static func forJoin(_ qrPayload: String) throws -> Self {
        let invitation = try Self(decoding: qrPayload)
        try invitation.checkJoinExpiry()
        return invitation
    }

    func checkJoinExpiry() throws {
        if destination == .bonjour { try Self.checkLocalCandidate(expiresAt) }
        else { try checkExpiry() }
    }

    // This only bounds candidates for a clock check. The host enforces the original deadline.
    static func checkLocalCandidate(_ expiry: Date, now: Date = Date()) throws {
        guard expiry.timeIntervalSince(now) > -24 * 60 * 60 else { throw LANError.invitationExpired }
    }

    private init(decoding qrPayload: String) throws {
        let fields: [Substring]
        let destination: Destination
        if qrPayload.hasPrefix(Self.localPrefix), qrPayload.utf8.count <= 256 {
            fields = qrPayload.dropFirst(Self.localPrefix.count).split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count == 4 else { throw LANError.invalidInvitation }
            destination = .bonjour
        } else if qrPayload.hasPrefix(Self.routedPrefix), qrPayload.utf8.count <= 512 {
            fields = qrPayload.dropFirst(Self.routedPrefix.count).split(separator: "|", omittingEmptySubsequences: false)
            guard fields.count == 7 || fields.count == 8,
                  let port = UInt16(fields[6]), port > 0 else { throw LANError.invalidInvitation }
            let host = String(fields[5])
            switch (fields[4], fields.count) {
            case ("tailscale", 7):
                guard case .tailscale(let name) = try? BackupAccessRoute.tailscale(host: host).validated(),
                      BackupAccessRoute.isTailscaleIP(name) else {
                    throw LANError.invalidInvitation
                }
                destination = .tailscale(host: name, port: port)
            case ("relay", 8):
                guard case .relay(let name, _) = try? BackupAccessRoute.relay(host: host, port: port).validated(),
                      let ticket = Self.key(fields[7]) else { throw LANError.invalidInvitation }
                destination = .relay(host: name, port: port, ticket: ticket)
            default: throw LANError.invalidInvitation
            }
        } else {
            throw LANError.invalidInvitation
        }
        guard let id = UUID(uuidString: String(fields[0])),
              let token = Self.key(fields[1]), let fingerprint = Self.key(fields[2]),
              let expiry = Int64(fields[3]), (1...253_402_300_799).contains(expiry) else {
            throw LANError.invalidInvitation
        }
        self.init(id: id, token: token, fingerprint: fingerprint,
                  expiresAt: Date(timeIntervalSince1970: Double(expiry)), destination: destination)
    }

    public var qrPayload: String {
        var fields = [id.uuidString, token.base64EncodedString(), fingerprint.base64EncodedString(),
                      String(Int64(expiresAt.timeIntervalSince1970))]
        switch destination {
        case .bonjour:
            return Self.localPrefix + fields.joined(separator: ":")
        case .tailscale(let host, let port):
            fields += ["tailscale", host, String(port)]
        case .relay(let host, let port, let ticket):
            fields += ["relay", host, String(port), ticket.base64EncodedString()]
        }
        return Self.routedPrefix + fields.joined(separator: "|")
    }

    func miniProgramCode(network: WebNetwork, port: UInt16) -> String? {
        guard case .bonjour = destination, network.address != .loopback, port >= 32768 else { return nil }
        return "memolight-wx:1:\(network.address):\(port):\(qrPayload)"
    }

    private static func key(_ field: Substring) -> Data? {
        guard let bytes = Data(base64Encoded: String(field)), bytes.count == 32 else { return nil }
        return bytes
    }

    func checkExpiry() throws {
        guard expiresAt > Date() else { throw LANError.invitationExpired }
    }

    func addressed(to destination: Destination) -> Self {
        Self(id: id, token: token, fingerprint: fingerprint, expiresAt: expiresAt, destination: destination)
    }

    static func make(fingerprint: Data) throws -> Self {
        try Self(token: randomKey(), fingerprint: fingerprint, expiresAt: Date().addingTimeInterval(lifetime))
    }

    static func randomKey() throws -> Data {
        var key = Data(count: 32)
        let status = key.withUnsafeMutableBytes { bytes in
            guard let address = bytes.baseAddress else { return errSecAllocate }
            return SecRandomCopyBytes(kSecRandomDefault, bytes.count, address)
        }
        guard status == errSecSuccess else { throw LANError.identityUnavailable(String(status)) }
        return key
    }
}

func securelyMatches(_ lhs: Data, _ rhs: Data) -> Bool {
    guard lhs.count == rhs.count else { return false }
    return zip(lhs, rhs).reduce(UInt8.zero) { difference, pair in difference | (pair.0 ^ pair.1) } == 0
}
