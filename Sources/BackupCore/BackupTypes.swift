import CryptoKit
import Foundation

public enum BackupDirection: String, Codable, Sendable, CaseIterable {
    case iphoneToMac, macToIPhone
}

/// Describes one photo by its lowercase SHA-256 digest and original byte count.
/// The display name is metadata and is never a path component.
public struct PhotoDescriptor: Codable, Equatable, Sendable {
    public let digest: String
    public let byteCount: Int64
    public let displayName: String

    public init(digest: String, byteCount: Int64, displayName: String) {
        self.digest = digest
        self.byteCount = byteCount
        self.displayName = displayName
    }

    package var isValid: Bool {
        byteCount > 0 && Self.isDigest(digest) && !displayName.isEmpty && displayName.utf8.count <= 1024
    }

    package static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

public enum PhotoPresence: String, Codable, Sendable {
    case missing, alreadyPresent
}

public enum PhotoCommit: String, Codable, Sendable {
    case stored, alreadyPresent
}

public let photoChunkSize = 64 * 1024

public func sha256Hex(_ digest: SHA256.Digest) -> String {
    digest.map { String(format: "%02x", $0) }.joined()
}
