import CryptoKit
import Foundation

/// Short-lived public service metadata. Possession alone cannot authorize a backup.
public struct NearbyOffer: Sendable, Equatable {
    /// Optional discovery hint. The GATT offer and TLS establish the actual identity.
    public struct Advertisement: Sendable, Equatable {
        public let displayID: String
        public let isBluetooth: Bool

        public var name: String { "ML\(displayID)\(isBluetooth ? "B" : "L")" }

        fileprivate init(id: UUID, isBluetooth: Bool) {
            displayID = NearbyOffer.shortID(for: id)
            self.isBluetooth = isBluetooth
        }

        public init?(name: String) {
            let bytes = name.utf8
            guard bytes.count == 9, bytes.starts(with: "ML".utf8),
                  let channel = bytes.last, channel == 0x42 || channel == 0x4c else { return nil }
            let id = bytes.dropFirst(2).dropLast()
            guard id.allSatisfy({ (0x30...0x39).contains($0) || (0x41...0x46).contains($0) }) else { return nil }
            displayID = String(decoding: id, as: UTF8.self)
            isBluetooth = channel == 0x42
        }
    }

    private static let prefix = "memolight-nearby:1:"
    let id: UUID
    let fingerprint: Data
    let expiresAt: Date
    private let psm: UInt16

    public var bluetoothPSM: UInt16? { psm == 0 ? nil : psm }
    public var advertisement: Advertisement { Advertisement(id: id, isBluetooth: psm != 0) }
    var serviceName: String { "Memolight-\(id.uuidString.lowercased())" }

    static func shortID(for id: UUID) -> String { String(id.uuidString.prefix(6)).uppercased() }

    init(invitation: LANInvitation, psm: UInt16) {
        id = invitation.id
        fingerprint = invitation.fingerprint
        expiresAt = invitation.expiresAt
        self.psm = psm
    }

    public init(encoded: String) throws {
        try self.init(decoding: encoded)
        try checkExpiry()
    }

    /// Decodes a GATT offer for a pinned connection that can check the host's clock.
    public static func forJoin(_ encoded: String) throws -> Self {
        let offer = try Self(decoding: encoded)
        try LANInvitation.checkLocalCandidate(offer.expiresAt)
        return offer
    }

    private init(decoding encoded: String) throws {
        guard encoded.utf8.count <= 256, encoded.hasPrefix(Self.prefix) else { throw LANError.invalidInvitation }
        let fields = encoded.dropFirst(Self.prefix.count).split(separator: "|", omittingEmptySubsequences: false)
        guard fields.count == 4, let id = UUID(uuidString: String(fields[0])),
              id.uuidString.lowercased() == fields[0],
              let pin = Data(base64Encoded: String(fields[1])), pin.count == 32,
              pin.base64EncodedString() == fields[1],
              let expiry = Int64(fields[2]), (1...253_402_300_799).contains(expiry), String(expiry) == fields[2],
              let psm = UInt16(fields[3]), psm <= 255, String(psm) == fields[3] else {
            throw LANError.invalidInvitation
        }
        self.id = id
        fingerprint = pin
        expiresAt = Date(timeIntervalSince1970: Double(expiry))
        self.psm = psm
    }

    public var encoded: String {
        let fields = [id.uuidString.lowercased(), fingerprint.base64EncodedString(),
                      String(Int64(expiresAt.timeIntervalSince1970)), String(psm)]
        return Self.prefix + fields.joined(separator: "|")
    }

    func checkExpiry() throws {
        guard expiresAt > Date() else { throw LANError.invitationExpired }
    }

    /// The UI compares this value on both devices before either approves the session.
    func verificationCode(nonce: Data) throws -> String {
        guard nonce.count == 32 else { throw LANError.invalidInvitation }
        var hash = SHA256()
        hash.update(data: Data("Memolight nearby verification v1\n".utf8))
        hash.update(data: Data(id.uuidString.lowercased().utf8))
        hash.update(data: fingerprint)
        hash.update(data: nonce)
        let bytes = Array(hash.finalize().prefix(8))
        return stride(from: 0, to: bytes.count, by: 2).map {
            String(format: "%02X%02X", bytes[$0], bytes[$0 + 1])
        }.joined(separator: "-")
    }
}
