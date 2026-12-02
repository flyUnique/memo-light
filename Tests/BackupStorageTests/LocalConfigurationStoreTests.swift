import BackupCore
import BackupStorage
import Foundation
import SQLite3
import Testing

struct LocalConfigurationStoreTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var url: URL { directory.appendingPathComponent("settings.sqlite3") }
    private var store: LocalConfigurationStore { LocalConfigurationStore(databaseURL: url) }

    private static let tailnet = SavedConnectionSettings(tailscaleHost: "mac.test.ts.net")

    @Test
    func newInstallationHasDefaultsAndReopenedStoreReadsBothSettings() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = try store.configuration()
        #expect(configuration.folderBookmark == nil)
        #expect(configuration.connectionSettings == SavedConnectionSettings())
        let bookmark = Data([0, 255, 0, 100])
        try store.setBackupPreferences(connectionSettings: Self.tailnet)
        try store.setFolderBookmark(bookmark)
        let reopened = try LocalConfigurationStore(databaseURL: url).configuration()
        #expect(reopened.folderBookmark == bookmark)
        #expect(reopened.connectionSettings == Self.tailnet)
    }

    @Test
    func readersSeeCommittedSettingsWhileAnotherWindowIsWriting() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try store.setBackupPreferences(connectionSettings: Self.tailnet)
        var writer: OpaquePointer?
        try #require(sqlite3_open(url.path, &writer) == SQLITE_OK)
        defer { sqlite3_close(writer) }
        try #require(sqlite3_exec(writer, "BEGIN IMMEDIATE; UPDATE settings SET tailscale_host = 'pending.ts.net'",
                                  nil, nil, nil) == SQLITE_OK)
        defer { sqlite3_exec(writer, "ROLLBACK", nil, nil, nil) }
        #expect(try store.configuration().connectionSettings == Self.tailnet)
    }

    @Test
    func migrationCanBeRetriedAndNeverOverwritesASelectedFolder() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let legacy = Data([10, 0, 11])
        try store.setBackupPreferences(connectionSettings: Self.tailnet)
        let imported = try store.configuration(importingLegacyBookmark: legacy)
        #expect(imported.folderBookmark == legacy)
        #expect(imported.connectionSettings == Self.tailnet)
        let replacement = Data([12, 0, 13])
        try store.setFolderBookmark(replacement)
        #expect(try store.configuration(importingLegacyBookmark: legacy).folderBookmark == replacement)
    }

    @Test
    func concurrentFirstWritesPreserveIndependentFields() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = self.url
        let bookmark = Data([99])
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask { try LocalConfigurationStore(databaseURL: url).setBackupPreferences(connectionSettings: Self.tailnet) }
                group.addTask { try LocalConfigurationStore(databaseURL: url).setFolderBookmark(bookmark) }
            }
            try await group.waitForAll()
        }
        let saved = try store.configuration()
        #expect(saved.folderBookmark == bookmark)
        #expect(saved.connectionSettings == Self.tailnet)
    }

    @Test
    func failedWriteRollsBackAndKeepsExistingSettings() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let bookmark = Data([0, 42])
        try store.setFolderBookmark(bookmark)
        try sql("""
            CREATE TRIGGER reject_change AFTER UPDATE ON settings
            BEGIN SELECT RAISE(ABORT, 'write rejected'); END;
            """)
        #expect(throws: BackupError.self) { try store.setBackupPreferences(connectionSettings: Self.tailnet) }
        let saved = try store.configuration()
        #expect(saved.connectionSettings == SavedConnectionSettings())
        #expect(saved.folderBookmark == bookmark)
    }

    @Test
    func unsupportedOrUnversionedForeignDatabasesArePreserved() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try sql("CREATE TABLE newer_data (record TEXT); INSERT INTO newer_data VALUES ('preserve');")
        for version in [0, 2, 3] {
            try sql("PRAGMA user_version = \(version)")
            let original = try Data(contentsOf: url)
            #expect(throws: BackupError.self) { try store.configuration(importingLegacyBookmark: Data([10])) }
            #expect(try Data(contentsOf: url) == original)
        }
    }

    @Test
    func corruptFileIsNotReplacedByDefaults() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let corrupt = Data("unreadable settings database".utf8)
        try corrupt.write(to: url)
        #expect(throws: BackupError.self) { try store.configuration() }
        #expect(throws: BackupError.self) { try store.setBackupPreferences(connectionSettings: Self.tailnet) }
        #expect(try Data(contentsOf: url) == corrupt)
    }

    @Test
    func symbolicLinkCannotRedirectSettingsWrites() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try store.setBackupPreferences(connectionSettings: Self.tailnet)
        let original = directory.appendingPathComponent("original.sqlite3")
        try FileManager.default.moveItem(at: url, to: original)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: original)
        #expect(throws: BackupError.self) { try store.setBackupPreferences(connectionSettings: .init()) }
        let saved = try LocalConfigurationStore(databaseURL: original).configuration()
        #expect(saved.connectionSettings == Self.tailnet)
    }

    @Test
    func upgradesVersionOneAndIgnoresLegacyDirection() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bookmark = Data([0, 4, 0, 9])
        try sql("""
            CREATE TABLE settings (id INTEGER PRIMARY KEY, folder_bookmark BLOB, preferred_direction TEXT NOT NULL) STRICT;
            INSERT INTO settings VALUES (1, X'00040009', 'macToIPhone');
            CREATE TRIGGER reject_direction_change BEFORE UPDATE OF preferred_direction ON settings
            BEGIN SELECT RAISE(ABORT, 'legacy preference'); END;
            PRAGMA user_version = 1;
            """)
        let upgraded = try store.configuration(importingLegacyBookmark: Data([8]))
        #expect(upgraded.folderBookmark == bookmark)
        #expect(upgraded.connectionSettings == SavedConnectionSettings())
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("ConnectionSecrets").path))
        try store.setBackupPreferences(connectionSettings: Self.tailnet)
        #expect(try store.configuration().folderBookmark == bookmark)
        #expect(try store.configuration().connectionSettings == Self.tailnet)
    }

    @Test
    func versionTwoKeepsParametersWhileOlderWindowsChangeTheirChannel() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let bookmark = Data([0, 9])
        try store.setFolderBookmark(bookmark)
        let profiles = SavedConnectionSettings(tailscaleHost: "mac.test.ts.net", relayHost: "relay.example.org",
                                              relayPort: 8443, relayAccessKey: String(repeating: "71", count: 32))
        try store.setBackupPreferences(connectionSettings: profiles)
        try sql("UPDATE settings SET access_channel = 'relay'")
        let opened = try LocalConfigurationStore(databaseURL: url).configuration()
        #expect(opened.connectionSettings == profiles)
        #expect(opened.folderBookmark == bookmark)

        try sql("""
            UPDATE settings SET access_channel = 'tailscale';
            CREATE TRIGGER preserve_legacy_channel BEFORE UPDATE OF access_channel ON settings
            BEGIN SELECT RAISE(ABORT, 'legacy preference'); END;
            """)
        try store.setBackupPreferences(connectionSettings: .init(), replacing: opened)
        let cleared = try store.configuration()
        #expect(cleared.connectionSettings == SavedConnectionSettings())
        #expect(!cleared.relayKeyUnavailable)
        #expect(cleared.folderBookmark == bookmark)
    }

    @Test
    func interruptedSchemaUpgradeLeavesVersionOneIntact() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A conflicting column makes the fourth ALTER fail after three earlier ALTERs.
        try sql("""
            CREATE TABLE settings (id INTEGER PRIMARY KEY, folder_bookmark BLOB, preferred_direction TEXT, relay_port INTEGER);
            INSERT INTO settings VALUES (1, X'12', 'macToIPhone', 8443);
            PRAGMA user_version = 1;
            """)
        let original = try Data(contentsOf: url)
        #expect(throws: BackupError.self) { try store.configuration() }
        #expect(try Data(contentsOf: url) == original)
    }

    @Test
    func relayCredentialSurvivesRelaunchAndOtherProfileEditsWithoutPlaintextInDatabase() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let credential = UUID().uuidString.replacingOccurrences(of: "-", with: "") + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        var connection = SavedConnectionSettings(tailscaleHost: "100.64.0.1",
                                                 relayHost: "relay.example.org", relayPort: 8443, relayAccessKey: credential)
        try store.setBackupPreferences(connectionSettings: connection)
        let reopened = try LocalConfigurationStore(databaseURL: url).configuration()
        #expect(reopened.connectionSettings == connection)
        let keyFolder = directory.appendingPathComponent("ConnectionSecrets", isDirectory: true)
        let keyFile = keyFolder.appendingPathComponent("wrapping-key-v1")
        for (item, mode) in [(keyFile, 0o600), (keyFolder, 0o700)] {
            let permissions = try FileManager.default.attributesOfItem(atPath: item.path)[.posixPermissions] as? NSNumber
            #expect(permissions?.intValue == mode)
            #expect(try item.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        }
        let databaseBytes = try Data(contentsOf: url)
        #expect(databaseBytes.range(of: Data(credential.utf8)) == nil)
        #expect(try databaseBytes.range(of: Data(contentsOf: keyFile)) == nil)
        connection.tailscaleHost = "mac.test.ts.net"
        try store.setBackupPreferences(connectionSettings: connection)
        #expect(try store.configuration().connectionSettings == connection)
        connection.relayAccessKey = ""
        try store.setBackupPreferences(connectionSettings: connection)
        #expect(try store.configuration().connectionSettings.relayAccessKey.isEmpty == true)
    }

    @Test
    func unreadableCredentialPreservesUnrelatedPreferencesAndSealedCredential() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var connection = SavedConnectionSettings(relayHost: "relay.example.org", relayAccessKey: String(repeating: "a3", count: 32))
        let bookmark = Data([4, 7, 3])
        try store.setFolderBookmark(bookmark)
        try store.setBackupPreferences(connectionSettings: connection)
        let keyFile = directory.appendingPathComponent("ConnectionSecrets/wrapping-key-v1")
        let key = try Data(contentsOf: keyFile)
        try FileManager.default.removeItem(at: keyFile)
        let missing = try store.configuration()
        #expect(missing.relayKeyUnavailable)
        #expect(missing.connectionSettings.relayAccessKey.isEmpty)
        #expect(missing.folderBookmark == bookmark)
        var edited = missing.connectionSettings
        edited.tailscaleHost = "mac.test.ts.net"
        try store.setBackupPreferences(connectionSettings: edited, replacing: missing)
        #expect(try store.configuration().connectionSettings == edited)
        #expect(!FileManager.default.fileExists(atPath: keyFile.path))
        try key.write(to: keyFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyFile.path)
        connection.tailscaleHost = edited.tailscaleHost
        let restored = try store.configuration()
        #expect(!restored.relayKeyUnavailable)
        #expect(restored.connectionSettings == connection)
        #expect(restored.folderBookmark == bookmark)
        try sql("UPDATE settings SET relay_port = 4431")
        #expect(try store.configuration().relayKeyUnavailable)
        try sql("UPDATE settings SET relay_port = 443, relay_host = 'another.example.org'")
        #expect(try store.configuration().relayKeyUnavailable)
    }

    @Test
    func reenteringAnAccessKeyRecoversAMissingKeyAndPreservesMalformedKeyFiles() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        var connection = SavedConnectionSettings(relayHost: "relay.example.org", relayAccessKey: String(repeating: "12", count: 32))
        try store.setBackupPreferences(connectionSettings: connection)
        let keyFile = directory.appendingPathComponent("ConnectionSecrets/wrapping-key-v1")
        try Data([123]).write(to: keyFile)
        let damaged = try store.configuration()
        #expect(damaged.relayKeyUnavailable)
        connection.relayAccessKey = String(repeating: "81", count: 32)
        #expect(throws: BackupError.self) {
            try store.setBackupPreferences(connectionSettings: connection, replacing: damaged)
        }
        #expect(try Data(contentsOf: keyFile) == Data([123]))
        try FileManager.default.removeItem(at: keyFile)
        let missing = try store.configuration()
        try store.setBackupPreferences(connectionSettings: connection, replacing: missing)
        let recovered = try LocalConfigurationStore(databaseURL: url).configuration()
        #expect(!recovered.relayKeyUnavailable)
        #expect(recovered.connectionSettings == connection)
    }

    @Test
    func settingsSaveChecksOriginalDraftAndIgnoresIndependentFolderChanges() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = try store.configuration()
        let bookmark = Data([0, 41, 7])
        try store.setFolderBookmark(bookmark)
        let connection = SavedConnectionSettings(tailscaleHost: "mac.test.ts.net")
        try store.setBackupPreferences(connectionSettings: connection, replacing: original)
        #expect(throws: BackupError.self) {
            try store.setBackupPreferences(connectionSettings: .init(), replacing: original)
        }
        let saved = try store.configuration()
        #expect(saved.connectionSettings == connection)
        #expect(saved.folderBookmark == bookmark)
        try sql("CREATE TRIGGER reject_preferences AFTER UPDATE ON settings BEGIN SELECT RAISE(ABORT, 'reject'); END;")
        #expect(throws: BackupError.self) {
            try store.setBackupPreferences(connectionSettings: .init(), replacing: saved)
        }
        #expect(try store.configuration().connectionSettings == connection)
    }

    @Test
    func independentProfileTransactionsPreserveOtherColumnsAndDetectCredentialConflicts() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let initial = try store.configuration()
        let desired = SavedConnectionSettings(tailscaleHost: "mac.ts.net", relayHost: "relay.example.org",
                                              relayPort: 9443, relayAccessKey: String(repeating: "b3", count: 32))
        try store.setBackupPreferences(connectionSettings: desired, for: .relay, replacing: initial)
        #expect(try store.configuration().connectionSettings.tailscaleHost.isEmpty)
        try sql("""
            CREATE TRIGGER reject_relay_write BEFORE UPDATE OF relay_host,relay_port,relay_credential ON settings
            BEGIN SELECT RAISE(ABORT, 'unrelated write'); END;
            """)
        try store.setBackupPreferences(connectionSettings: desired, for: .tailscale, replacing: initial)
        #expect(try store.configuration().connectionSettings == desired)
        try sql("DROP TRIGGER reject_relay_write")
        try sql("UPDATE settings SET relay_credential=X'CA'")
        let damaged = try store.configuration()
        #expect(damaged.relayKeyUnavailable)
        try sql("UPDATE settings SET relay_credential=X'CB'")
        #expect(throws: BackupError.self) {
            try store.setBackupPreferences(connectionSettings: desired, for: .relay, replacing: damaged)
        }
        try store.setBackupPreferences(connectionSettings: .init(), for: .tailscale, replacing: damaged)
        #expect(try store.configuration().relayKeyUnavailable)
    }

    private func sql(_ statement: String) throws {
        var handle: OpaquePointer?
        let status = sqlite3_open(url.path, &handle)
        defer { sqlite3_close(handle) }
        try #require(status == SQLITE_OK)
        try #require(sqlite3_exec(handle, statement, nil, nil, nil) == SQLITE_OK)
    }
}
