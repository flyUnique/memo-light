import BackupCore
import BackupStorage
import Foundation
import SQLite3
import Testing

struct LocalConfigurationStoreTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var url: URL { directory.appendingPathComponent("settings.sqlite3") }
    private var store: LocalConfigurationStore { LocalConfigurationStore(databaseURL: url) }

    @Test
    func newInstallationHasDefaultsAndReopenedStoreReadsBothSettings() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = try store.configuration()
        #expect(configuration.folderBookmark == nil)
        #expect(configuration.preferredDirection == .iphoneToMac)
        let bookmark = Data([0, 255, 0, 100])
        try store.setPreferredDirection(.macToIPhone)
        try store.setFolderBookmark(bookmark)
        let reopened = try LocalConfigurationStore(databaseURL: url).configuration()
        #expect(reopened.folderBookmark == bookmark)
        #expect(reopened.preferredDirection == .macToIPhone)
    }

    @Test
    func migrationCanBeRetriedAndNeverOverwritesASelectedFolder() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let legacy = Data([10, 0, 11])
        try store.setPreferredDirection(.macToIPhone)
        let imported = try store.configuration(importingLegacyBookmark: legacy)
        #expect(imported.folderBookmark == legacy)
        #expect(imported.preferredDirection == .macToIPhone)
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
                group.addTask { try LocalConfigurationStore(databaseURL: url).setPreferredDirection(.macToIPhone) }
                group.addTask { try LocalConfigurationStore(databaseURL: url).setFolderBookmark(bookmark) }
            }
            try await group.waitForAll()
        }
        let saved = try store.configuration()
        #expect(saved.folderBookmark == bookmark)
        #expect(saved.preferredDirection == .macToIPhone)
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
        #expect(throws: BackupError.self) { try store.setPreferredDirection(.macToIPhone) }
        let saved = try store.configuration()
        #expect(saved.preferredDirection == .iphoneToMac)
        #expect(saved.folderBookmark == bookmark)
    }

    @Test
    func unsupportedOrUnversionedForeignDatabasesArePreserved() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try sql("CREATE TABLE newer_data (record TEXT); INSERT INTO newer_data VALUES ('preserve');")
        for version in [0, 2] {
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
        #expect(throws: BackupError.self) { try store.setPreferredDirection(.macToIPhone) }
        #expect(try Data(contentsOf: url) == corrupt)
    }

    @Test
    func symbolicLinkCannotRedirectSettingsWrites() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try store.setPreferredDirection(.macToIPhone)
        let original = directory.appendingPathComponent("original.sqlite3")
        try FileManager.default.moveItem(at: url, to: original)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: original)
        #expect(throws: BackupError.self) { try store.setPreferredDirection(.iphoneToMac) }
        let saved = try LocalConfigurationStore(databaseURL: original).configuration()
        #expect(saved.preferredDirection == .macToIPhone)
    }

    private func sql(_ statement: String) throws {
        var handle: OpaquePointer?
        let status = sqlite3_open(url.path, &handle)
        defer { sqlite3_close(handle) }
        try #require(status == SQLITE_OK)
        try #require(sqlite3_exec(handle, statement, nil, nil, nil) == SQLITE_OK)
    }
}
