import Foundation
import Security

public struct LANInvitation: Equatable, Sendable {
    public static let serviceType = "_memolight._tcp"
    public static let lifetime: TimeInterval = 120
    private static let prefix = "memolight-backup:1:"
    let id: UUID
    let token: Data
    let fingerprint: Data
    public let expiresAt: Date

    var serviceName: String { "Memolight-\(id.uuidString.lowercased())" }

    init(id: UUID = UUID(), token: Data, fingerprint: Data, expiresAt: Date) {
        self.id = id
        self.token = token
        self.fingerprint = fingerprint
        self.expiresAt = Date(timeIntervalSince1970: expiresAt.timeIntervalSince1970.rounded(.down))
    }

    public init(qrPayload: String) throws {
        guard qrPayload.utf8.count <= 256, qrPayload.hasPrefix(Self.prefix) else {
            throw LANError.invalidInvitation
        }
        let fields = qrPayload.dropFirst(Self.prefix.count).split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 4, let id = UUID(uuidString: String(fields[0])),
              let token = Data(base64Encoded: String(fields[1])), token.count == 32,
              let fingerprint = Data(base64Encoded: String(fields[2])), fingerprint.count == 32,
              let expiry = Int64(fields[3]), (1...253_402_300_799).contains(expiry) else {
            throw LANError.invalidInvitation
        }
        self.init(id: id, token: token, fingerprint: fingerprint, expiresAt: Date(timeIntervalSince1970: Double(expiry)))
        try checkExpiry()
    }

    public var qrPayload: String {
        Self.prefix + [
            id.uuidString, token.base64EncodedString(), fingerprint.base64EncodedString(),
            String(Int64(expiresAt.timeIntervalSince1970))
        ].joined(separator: ":")
    }

    func checkExpiry() throws {
        guard expiresAt > Date() else { throw LANError.invitationExpired }
    }

    static func make(fingerprint: Data) throws -> Self {
        var token = Data(count: 32)
        let status = token.withUnsafeMutableBytes { bytes in
            guard let address = bytes.baseAddress else { return errSecAllocate }
            return SecRandomCopyBytes(kSecRandomDefault, bytes.count, address)
        }
        guard status == errSecSuccess else { throw LANError.identityUnavailable(String(status)) }
        return Self(token: token, fingerprint: fingerprint, expiresAt: Date().addingTimeInterval(lifetime))
    }
}

func securelyMatches(_ lhs: Data, _ rhs: Data) -> Bool {
    guard lhs.count == rhs.count else { return false }
    return zip(lhs, rhs).reduce(UInt8.zero) { difference, pair in difference | (pair.0 ^ pair.1) } == 0
}
