import BackupCore
import Darwin
import Foundation
import SQLite3

/// A snapshot of the settings owned by this installation.
public struct LocalConfiguration: Sendable {
    /// The opaque security-scoped bookmark for the Mac's authorized backup location.
    public let folderBookmark: Data?
    /// Saved endpoints and the relay credential for the configured Mac.
    public let connectionSettings: SavedConnectionSettings
    /// A credential was saved but could not be opened on this installation. Other preferences remain usable.
    public let relayKeyUnavailable: Bool
    fileprivate let sealedCredential: Data?
}

/// Persists local settings in SQLite. Each operation opens its own connection and transaction.
public struct LocalConfigurationStore: Sendable {
    private let databaseURL: URL
    private var credentialProtection: RelayCredentialProtection {
        RelayCredentialProtection(directory: databaseURL.deletingLastPathComponent()
            .appendingPathComponent("ConnectionSecrets", isDirectory: true))
    }
    private static let unavailable = BackupError.storage("无法读写本机配置，请检查应用存储后重试。")
    // SQLite's SQLITE_TRANSIENT macro asks it to copy Swift's temporary binding storage.
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Uses a dedicated database at the given file URL. The first operation creates its directory and schema.
    public init(databaseURL: URL) {
        self.databaseURL = databaseURL
    }

    /// Selects the application's private settings location, separate from backup libraries and pairing keys.
    public static func applicationStore() throws -> Self {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw unavailable
        }
        return Self(databaseURL: support.appendingPathComponent("MemolightState/settings.sqlite3"))
    }

    /// Returns committed settings, importing the old bookmark only if the database has none.
    /// The caller can retire its legacy value after this operation returns successfully.
    public func configuration(importingLegacyBookmark legacy: Data? = nil) throws -> LocalConfiguration {
        try withDatabase { db in
            let snapshot: LocalConfiguration? = try transaction(in: db, writing: false) {
                guard try schemaVersion(in: db) == 2 else { return nil }
                let current = try readConfiguration(in: db)
                return legacy != nil && current.folderBookmark == nil ? nil : current
            }
            if let snapshot { return snapshot }

            // Another window may have migrated the schema or chosen a folder since the read.
            return try transaction(in: db, writing: true) {
                let current = try readConfiguration(in: db)
                guard current.folderBookmark == nil, let legacy else { return current }
                try writeBookmark(legacy, in: db)
                return LocalConfiguration(folderBookmark: legacy, connectionSettings: current.connectionSettings,
                                          relayKeyUnavailable: current.relayKeyUnavailable, sealedCredential: current.sealedCredential)
            }
        }
    }

    private func readConfiguration(in db: OpaquePointer) throws -> LocalConfiguration {
        let sql = """
            SELECT folder_bookmark, tailscale_host, relay_host, relay_port, relay_credential
            FROM settings WHERE id = 1
            """
        return try withStatement(sql, in: db) { row in
            guard sqlite3_step(row) == SQLITE_ROW,
                  sqlite3_column_type(row, 3) == SQLITE_INTEGER,
                  let port = UInt16(exactly: sqlite3_column_int64(row, 3)), port > 0 else { throw Self.unavailable }
            let relayHost = try text(row, 2)
            let sealed = try blob(row, 4)
            let credential = sealed.flatMap { try? credentialProtection.open($0, host: relayHost, port: port) }
            let connection = try SavedConnectionSettings(tailscaleHost: text(row, 1), relayHost: relayHost,
                                                         relayPort: port, relayAccessKey: credential ?? "")
            return try LocalConfiguration(folderBookmark: blob(row, 0),
                                          connectionSettings: connection, relayKeyUnavailable: sealed != nil && credential == nil,
                                          sealedCredential: sealed)
        }
    }

    private func text(_ row: OpaquePointer, _ index: Int32) throws -> String {
        guard sqlite3_column_type(row, index) == SQLITE_TEXT,
              let pointer = sqlite3_column_text(row, index) else { throw Self.unavailable }
        let bytes = UnsafeBufferPointer(start: pointer, count: Int(sqlite3_column_bytes(row, index)))
        guard !bytes.contains(0), let value = String(bytes: bytes, encoding: .utf8) else { throw Self.unavailable }
        return value
    }

    private func blob(_ row: OpaquePointer, _ index: Int32) throws -> Data? {
        if sqlite3_column_type(row, index) == SQLITE_NULL { return nil }
        guard sqlite3_column_type(row, index) == SQLITE_BLOB else { throw Self.unavailable }
        let length = Int(sqlite3_column_bytes(row, index))
        if length == 0 { return Data() }
        guard let bytes = sqlite3_column_blob(row, index) else { throw Self.unavailable }
        return Data(bytes: bytes, count: length)
    }

    /// Commits the specified profile in one transaction. Omitting the profile replaces both endpoints.
    /// An original snapshot checks for conflicts only within the fields being written.
    public func setBackupPreferences(connectionSettings settings: SavedConnectionSettings,
                                     for profile: SavedConnectionSettings.Profile? = nil,
                                     replacing original: LocalConfiguration? = nil) throws {
        try writeTransaction { db in
            let current = try readConfiguration(in: db)
            let old = current.connectionSettings
            for target in profile.map({ [$0] }) ?? SavedConnectionSettings.Profile.allCases {
                switch target {
                case .tailscale:
                    if let original, old.tailscaleHost != original.connectionSettings.tailscaleHost {
                        throw Self.conflictingEdit
                    }
                    try withStatement("UPDATE settings SET tailscale_host = ? WHERE id = 1", in: db) { statement in
                        try bindHost(settings.tailscaleHost, to: statement)
                        guard sqlite3_step(statement) == SQLITE_DONE, sqlite3_changes(db) == 1 else { throw Self.unavailable }
                    }
                case .relay:
                    if let original {
                        let expected = original.connectionSettings
                        guard old.relayHost == expected.relayHost, old.relayPort == expected.relayPort,
                              old.relayAccessKey == expected.relayAccessKey, current.sealedCredential == original.sealedCredential
                        else { throw Self.conflictingEdit }
                    }
                    try writeRelay(settings, current: current, in: db)
                }
            }
        }
    }

    private static let conflictingEdit = BackupError.storage("其他窗口已更新设置。请放弃本渠道的修改，载入最新设置。")

    private func bindHost(_ host: String, to statement: OpaquePointer) throws {
        guard host.utf8.count <= 255, !host.utf8.contains(0),
              sqlite3_bind_text(statement, 1, host, -1, Self.transient) == SQLITE_OK else { throw Self.unavailable }
    }

    private func writeRelay(_ settings: SavedConnectionSettings, current: LocalConfiguration, in db: OpaquePointer) throws {
        let old = current.connectionSettings
        let sameCredential = settings.relayHost.caseInsensitiveCompare(old.relayHost) == .orderedSame &&
            settings.relayPort == old.relayPort && settings.relayAccessKey == old.relayAccessKey
        let update = "UPDATE settings SET relay_host = ?, relay_port = ?, relay_credential = ? WHERE id = 1"
        try withStatement(update, in: db) { statement in
            try bindHost(settings.relayHost, to: statement)
            guard settings.relayPort > 0 else { throw Self.unavailable }
            let encrypted: Data?
            if sameCredential {
                // Preserve sealed bytes even when the wrapping key is unavailable.
                encrypted = current.sealedCredential
            } else if settings.relayAccessKey.isEmpty {
                encrypted = nil
            } else {
                encrypted = try credentialProtection.seal(settings.relayAccessKey, host: settings.relayHost, port: settings.relayPort)
            }
            guard sqlite3_bind_int(statement, 2, Int32(settings.relayPort)) == SQLITE_OK,
                  bindBlob(encrypted, at: 3, to: statement) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_DONE, sqlite3_changes(db) == 1 else { throw Self.unavailable }
        }
    }

    /// Replaces only the authorized folder bookmark. On failure the previous settings remain committed.
    public func setFolderBookmark(_ bookmark: Data) throws {
        try writeTransaction { db in
            try writeBookmark(bookmark, in: db)
        }
    }

    private func writeBookmark(_ bookmark: Data, in db: OpaquePointer) throws {
        try withStatement("UPDATE settings SET folder_bookmark = ? WHERE id = 1", in: db) { statement in
            guard bindBlob(bookmark, at: 1, to: statement) == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE,
                  sqlite3_changes(db) == 1 else { throw Self.unavailable }
        }
    }

    private func bindBlob(_ value: Data?, at index: Int32, to statement: OpaquePointer) -> Int32 {
        guard let value else { return sqlite3_bind_null(statement, index) }
        return value.withUnsafeBytes { buffer in
            if buffer.isEmpty { return sqlite3_bind_zeroblob(statement, index, 0) }
            return sqlite3_bind_blob64(statement, index, buffer.baseAddress, UInt64(buffer.count), Self.transient)
        }
    }

    private func withDatabase<T>(_ operation: (OpaquePointer) throws -> T) throws -> T {
        guard databaseURL.isFileURL else { throw Self.unavailable }
        let directory = databaseURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw Self.unavailable
        }
        // /var is a system symlink. Resolve ancestors before asking SQLite to reject a
        // redirect at either the dedicated settings directory or the database itself.
        guard let resolved = realpath(directory.deletingLastPathComponent().path, nil) else { throw Self.unavailable }
        defer { free(resolved) }
        let file = URL(fileURLWithPath: String(cString: resolved)).appendingPathComponent(directory.lastPathComponent)
            .appendingPathComponent(databaseURL.lastPathComponent)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW
        let status = sqlite3_open_v2(file.path, &handle, flags, nil)
        defer { sqlite3_close(handle) }
        guard status == SQLITE_OK, let db = handle,
              sqlite3_busy_timeout(db, 1000) == SQLITE_OK else { throw Self.unavailable }

        return try operation(db)
    }

    private func writeTransaction<T>(_ operation: (OpaquePointer) throws -> T) throws -> T {
        try withDatabase { db in try transaction(in: db, writing: true) { try operation(db) } }
    }

    private func transaction<T>(in db: OpaquePointer, writing: Bool, _ operation: () throws -> T) throws -> T {
        try execute(writing ? "BEGIN IMMEDIATE" : "BEGIN", in: db)
        do {
            if writing { try prepareSchema(in: db) }
            let result = try operation()
            try execute("COMMIT", in: db)
            return result
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private func schemaVersion(in db: OpaquePointer) throws -> Int32 {
        try withStatement("PRAGMA user_version", in: db) { statement in
            guard sqlite3_step(statement) == SQLITE_ROW else { throw Self.unavailable }
            return sqlite3_column_int(statement, 0)
        }
    }

    private func prepareSchema(in db: OpaquePointer) throws {
        switch try schemaVersion(in: db) {
        case 2: return
        case 0:
            // Only initialize an empty database. An unversioned database may belong to another format.
            try withStatement("SELECT 1 FROM sqlite_schema LIMIT 1", in: db) { statement in
                guard sqlite3_step(statement) == SQLITE_DONE else { throw Self.unavailable }
            }
            // Keep the v1 column for schema compatibility. Current settings never read or update it.
            try execute("""
                CREATE TABLE settings (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    folder_bookmark BLOB,
                    preferred_direction TEXT NOT NULL CHECK (preferred_direction IN ('iphoneToMac', 'macToIPhone'))
                ) STRICT;
                INSERT INTO settings VALUES (1, NULL, 'iphoneToMac');
                """, in: db)
            fallthrough
        case 1:
            // Older releases use access_channel. Keep the v2 schema compatible while selecting the route in memory.
            try execute("""
                ALTER TABLE settings ADD COLUMN access_channel TEXT NOT NULL DEFAULT 'localNetwork'
                    CHECK (access_channel IN ('localNetwork', 'tailscale', 'relay'));
                ALTER TABLE settings ADD COLUMN tailscale_host TEXT NOT NULL DEFAULT '';
                ALTER TABLE settings ADD COLUMN relay_host TEXT NOT NULL DEFAULT '';
                ALTER TABLE settings ADD COLUMN relay_port INTEGER NOT NULL DEFAULT 443 CHECK (relay_port BETWEEN 1 AND 65535);
                ALTER TABLE settings ADD COLUMN relay_credential BLOB;
                PRAGMA user_version = 2;
                """, in: db)
        default:
            throw BackupError.storage("此版本无法读取本机配置，请更新「光影拾记」后重试。")
        }
    }

    private func execute(_ sql: String, in db: OpaquePointer) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Self.unavailable }
    }

    private func withStatement<T>(_ sql: String, in db: OpaquePointer,
                                  _ operation: (OpaquePointer) throws -> T) throws -> T {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw Self.unavailable }
        defer { sqlite3_finalize(statement) }
        return try operation(statement)
    }
}
