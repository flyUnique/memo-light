#if os(macOS)
import CryptoKit
import Foundation
import Security
import X509

struct TLSIdentity {
    private static let lock = NSLock()
    let identity: SecIdentity
    let fingerprint: Data

    private init(certificate: SecCertificate, key: SecKey) throws {
        guard let identity = SecIdentityCreate(nil, certificate, key) else {
            throw LANError.identityUnavailable("TLS identity")
        }
        self.identity = identity
        fingerprint = Data(SHA256.hash(data: SecCertificateCopyData(certificate) as Data))
    }

    static func installation(label: String = (Bundle.main.bundleIdentifier ?? "Memolight") + ".backup.local-tls.v1") throws -> Self {
        try lock.withLock {
            let tag = Data(label.utf8)
            let key = try installedKey(label: label, tag: tag)
            return try installedIdentity(label: label, key: key)
        }
    }

    static func generate() throws -> Self {
        let key = try makeKey()
        return try Self(certificate: makeCertificate(key: key), key: key)
    }

    private static func installedKey(label: String, tag: Data) throws -> SecKey {
        var item: CFTypeRef?
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrApplicationTag as String: tag,
            kSecReturnRef as String: true
        ]
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let item, CFGetTypeID(item) == SecKeyGetTypeID() {
            return item as! SecKey
        }
        guard status == errSecItemNotFound else { throw keychainError(status) }
        return try makeKey(privateAttributes: [
            kSecAttrApplicationTag as String: tag,
            kSecAttrLabel as String: label,
            kSecAttrIsPermanent as String: true
        ])
    }

    private static func makeKey(privateAttributes: [String: Any] = [:]) throws -> SecKey {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrIsExtractable as String: false,
            kSecPrivateKeyAttrs as String: privateAttributes
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw LANError.identityUnavailable(error?.takeRetainedValue().localizedDescription ?? "Keychain")
        }
        return key
    }

    private static func installedIdentity(label: String, key: SecKey) throws -> Self {
        var item: CFTypeRef?
        // The file-based Keychain normalizes a certificate item's label to the
        // certificate's subject. A generic item provides a stable unique lookup.
        let record: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: label,
            kSecAttrAccount as String: "x509"
        ]
        var query = record
        query[kSecReturnData as String] = true
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw keychainError(status) }
        if status == errSecSuccess, let bytes = item as? Data,
           let certificate = SecCertificateCreateWithData(nil, bytes as CFData),
           let identity = try? Self(certificate: certificate, key: key) {
            return identity
        }
        // A restored certificate can outlive its non-exportable private key.
        let certificate = try makeCertificate(key: key)
        let identity = try Self(certificate: certificate, key: key)
        let data = SecCertificateCopyData(certificate)
        let saved: OSStatus
        if status == errSecSuccess {
            saved = SecItemUpdate(record as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        } else {
            var attributes = record
            attributes[kSecValueData as String] = data
            saved = SecItemAdd(attributes as CFDictionary, nil)
        }
        guard saved == errSecSuccess else { throw keychainError(saved) }
        return identity
    }

    private static func makeCertificate(key: SecKey) throws -> SecCertificate {
        let key = try Certificate.PrivateKey(key)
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
        let bytes = try certificate.serializeAsPEM().derBytes
        guard let result = SecCertificateCreateWithData(nil, Data(bytes) as CFData) else {
            throw LANError.identityUnavailable("X.509")
        }
        return result
    }

    private static func keychainError(_ status: OSStatus) -> LANError {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? String(status)
        return .identityUnavailable(message)
    }
}
#endif
