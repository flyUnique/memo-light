#if os(macOS)
import CryptoKit
import Foundation
import Security
import X509

struct TLSIdentity {
    let identity: SecIdentity
    let fingerprint: Data

    static func installation() throws -> Self {
        let directory = try PairingIdentityFile.installationDirectory()
        return try installation(in: directory)
    }

    static func installation(in directory: URL) throws -> Self {
        do {
            let data = try PairingIdentityFile.loadOrCreate(in: directory) {
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                return try encoder.encode(StoredIdentity())
            }
            let stored = try PropertyListDecoder().decode(StoredIdentity.self, from: data)
            return try Self(stored)
        } catch let error as LANError {
            throw error
        } catch {
            throw LANError.identityUnavailable("Invalid local TLS identity")
        }
    }

    static func generate() throws -> Self {
        try Self(StoredIdentity())
    }

    private init(_ stored: StoredIdentity) throws {
        guard stored.version == 1 else { throw LANError.identityUnavailable("Unsupported identity version") }
        let key = try P256.Signing.PrivateKey(rawRepresentation: stored.privateKey)
        let certificate = try Certificate(derEncoded: Array(stored.certificate))
        guard certificate.publicKey == Certificate.PublicKey(key.publicKey),
              certificate.issuer == certificate.subject,
              certificate.publicKey.isValidSignature(certificate.signature, for: certificate) else {
            throw LANError.identityUnavailable("Certificate does not match the local identity")
        }

        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrIsPermanent as String: false,
            kSecAttrIsExtractable as String: false
        ]
        guard let securityKey = SecKeyCreateWithData(key.x963Representation as CFData, attributes as CFDictionary, nil),
              let securityCertificate = SecCertificateCreateWithData(nil, stored.certificate as CFData),
              let identity = SecIdentityCreate(nil, securityCertificate, securityKey) else {
            throw LANError.identityUnavailable("Cannot construct TLS identity")
        }
        self.identity = identity
        fingerprint = Data(SHA256.hash(data: stored.certificate))
    }

    private struct StoredIdentity: Codable {
        let version: Int
        let privateKey: Data
        let certificate: Data

        init() throws {
            let signingKey = P256.Signing.PrivateKey()
            let key = Certificate.PrivateKey(signingKey)
            let name = try DistinguishedName { CommonName("Memolight Local Backup") }
            let now = Date()
            let certificate = try Certificate(
                version: .v3,
                serialNumber: .init(),
                publicKey: key.publicKey,
                notValidBefore: now.addingTimeInterval(-3600),
                notValidAfter: now.addingTimeInterval(10 * 365 * 24 * 3600),
                issuer: name,
                subject: name,
                signatureAlgorithm: .ecdsaWithSHA256,
                extensions: .init(),
                issuerPrivateKey: key
            )
            version = 1
            privateKey = signingKey.rawRepresentation
            self.certificate = Data(try certificate.serializeAsPEM().derBytes)
        }
    }
}
#endif
