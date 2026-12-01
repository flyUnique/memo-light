#if os(macOS)
@testable import BackupLAN
import Foundation
import Testing

@Suite
final class TLSIdentityTests: Sendable {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var directory: URL { root.appendingPathComponent("Identity") }
    private var file: URL { directory.appendingPathComponent("identity-v1.plist") }

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    @Test
    func reloadedIdentityKeepsItsFingerprintAndCompletesPinnedTLSHandshake() async throws {
        let original = try TLSIdentity.installation(in: directory)
        let reloaded = try TLSIdentity.installation(in: directory)
        let independent = try TLSIdentity.installation(in: root.appendingPathComponent("Other"))
        #expect(reloaded.fingerprint == original.fingerprint)
        #expect(independent.fingerprint != original.fingerprint)
        #expect(try permissions(at: directory) == 0o700)
        #expect(try permissions(at: file) == 0o600)
        #expect(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)

        let host = try await LANHost.start(direction: .iphoneToMac, identity: reloaded, advertise: false)
        #expect(host.invitation.fingerprint == original.fingerprint)
        async let accepting = host.accept()
        let client = try await LANSession.connect(invitation: host.invitation, endpoint: host.loopbackEndpoint)
        let server = try await accepting
        await client.disconnect()
        await server.waitForDisconnect()
    }

    @Test
    func concurrentFirstUsePublishesOneIdentity() async throws {
        let directory = self.directory
        let result = try await withThrowingTaskGroup(of: Data.self) { group in
            for _ in 0..<12 {
                group.addTask { try TLSIdentity.installation(in: directory).fingerprint }
            }
            var fingerprints = Set<Data>()
            for try await fingerprint in group { fingerprints.insert(fingerprint) }
            return fingerprints
        }
        #expect(result.count == 1)
        #expect(try result.contains(TLSIdentity.installation(in: directory).fingerprint))
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == [file.lastPathComponent])
    }

    @Test(arguments: [false, true])
    func leftoverStagingFileIsDiscardedOnNextOpen(alreadyInstalled: Bool) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let original = alreadyInstalled ? try TLSIdentity.installation(in: directory).fingerprint : nil
        let other = root.appendingPathComponent("Other")
        let unpublished = try TLSIdentity.installation(in: other)
        let staged = try Data(contentsOf: other.appendingPathComponent(file.lastPathComponent))
        let pending = directory.appendingPathComponent(".pending-identity-v1")
        try #require(FileManager.default.createFile(atPath: pending.path, contents: staged,
                                                    attributes: [.posixPermissions: 0o600]))

        let recovered = try TLSIdentity.installation(in: directory).fingerprint
        if let original { #expect(recovered == original) }
        #expect(recovered != unpublished.fingerprint)
        #expect(try TLSIdentity.installation(in: directory).fingerprint == recovered)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == [file.lastPathComponent])
    }

    @Test
    func invalidIdentityDoesNotReplaceTheExistingFile() throws {
        _ = try TLSIdentity.installation(in: directory)
        let invalid = Data("incomplete record".utf8)
        try invalid.write(to: file)
        #expect(throws: LANError.self) { _ = try TLSIdentity.installation(in: directory) }
        #expect(try Data(contentsOf: file) == invalid)
    }

    enum RecordChange: CaseIterable {
        case unsupportedVersion, mismatchedPrivateKey
    }

    @Test(arguments: RecordChange.allCases)
    func alteredRecordDoesNotRotateIdentity(change: RecordChange) throws {
        let other = root.appendingPathComponent("Other")
        _ = try TLSIdentity.installation(in: directory)
        var record = try propertyList(at: file)
        switch change {
        case .unsupportedVersion:
            record["version"] = 2
        case .mismatchedPrivateKey:
            _ = try TLSIdentity.installation(in: other)
            let otherRecord = try propertyList(at: other.appendingPathComponent(file.lastPathComponent))
            record["privateKey"] = try #require(otherRecord["privateKey"] as? Data)
        }
        let modified = try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0)
        try modified.write(to: file)
        #expect(throws: LANError.self) { _ = try TLSIdentity.installation(in: directory) }
        #expect(try Data(contentsOf: file) == modified)
    }

    @Test(arguments: [false, true])
    func rejectsSymbolicLinksToPrivateIdentity(fileLink: Bool) throws {
        _ = try TLSIdentity.installation(in: directory)
        let original = fileLink ? file : directory
        let relocated = root.appendingPathComponent("relocated")
        try FileManager.default.moveItem(at: original, to: relocated)
        try FileManager.default.createSymbolicLink(at: original, withDestinationURL: relocated)
        #expect(throws: LANError.self) { _ = try TLSIdentity.installation(in: directory) }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: original.path) == relocated.path)
    }

    @Test(arguments: [false, true])
    func refusesExistingGroupReadableIdentity(filePermissions: Bool) throws {
        _ = try TLSIdentity.installation(in: directory)
        let original = try Data(contentsOf: file)
        let target = filePermissions ? file : directory
        try FileManager.default.setAttributes([.posixPermissions: filePermissions ? 0o640 : 0o750],
                                             ofItemAtPath: target.path)
        #expect(throws: LANError.self) { _ = try TLSIdentity.installation(in: directory) }
        #expect(try Data(contentsOf: file) == original)
    }

    private func permissions(at url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try #require(attributes[.posixPermissions] as? Int)
    }

    private func propertyList(at url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        return try #require(PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any])
    }
}
#endif
