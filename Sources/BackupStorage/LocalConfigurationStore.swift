import BackupCore
import Darwin
import Foundation
import SQLite3

/// A snapshot of the settings owned by this installation.
public struct LocalConfiguration: Sendable {
    /// The opaque security-scoped bookmark for the Mac's authorized backup location.
    public let folderBookmark: Data?
    /// The direction to offer when starting a new pairing.
    public let preferredDirection: BackupDirection
}

/// Persists local settings in SQLite. Each operation opens its own connection and transaction.
public struct LocalConfigurationStore: Sendable {
    private let databaseURL: URL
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
        try transaction { db in
            let current = try readConfiguration(in: db)
            guard current.folderBookmark == nil, let legacy else { return current }
            try writeBookmark(legacy, in: db)
            return LocalConfiguration(folderBookmark: legacy, preferredDirection: current.preferredDirection)
        }
    }

    private func readConfiguration(in db: OpaquePointer) throws -> LocalConfiguration {
        let sql = "SELECT preferred_direction, folder_bookmark FROM settings WHERE id = 1"
        return try withStatement(sql, in: db) { row in
            guard sqlite3_step(row) == SQLITE_ROW, sqlite3_column_type(row, 0) == SQLITE_TEXT,
                  let text = sqlite3_column_text(row, 0),
                  let direction = BackupDirection(rawValue: String(cString: text)) else { throw Self.unavailable }
            if sqlite3_column_type(row, 1) == SQLITE_NULL {
                return LocalConfiguration(folderBookmark: nil, preferredDirection: direction)
            }
            guard sqlite3_column_type(row, 1) == SQLITE_BLOB else { throw Self.unavailable }
            let length = Int(sqlite3_column_bytes(row, 1))
            var bookmark = Data()
            if length > 0 {
                guard let bytes = sqlite3_column_blob(row, 1) else { throw Self.unavailable }
                bookmark = Data(bytes: bytes, count: length)
            }
            return LocalConfiguration(folderBookmark: bookmark, preferredDirection: direction)
        }
    }

    /// Replaces only the authorized folder bookmark. On failure the previous settings remain committed.
    public func setFolderBookmark(_ bookmark: Data) throws {
        try transaction { db in
            try writeBookmark(bookmark, in: db)
        }
    }

    /// Updates the default direction without changing the selected folder or any live pairing.
    public func setPreferredDirection(_ direction: BackupDirection) throws {
        try transaction { db in
            try withStatement("UPDATE settings SET preferred_direction = ? WHERE id = 1", in: db) { statement in
                guard sqlite3_bind_text(statement, 1, direction.rawValue, -1, Self.transient) == SQLITE_OK,
                      sqlite3_step(statement) == SQLITE_DONE, sqlite3_changes(db) == 1 else { throw Self.unavailable }
            }
        }
    }

    private func writeBookmark(_ bookmark: Data, in db: OpaquePointer) throws {
        try withStatement("UPDATE settings SET folder_bookmark = ? WHERE id = 1", in: db) { statement in
            let bound = bookmark.withUnsafeBytes { buffer in
                if buffer.isEmpty { return sqlite3_bind_zeroblob(statement, 1, 0) }
                return sqlite3_bind_blob64(statement, 1, buffer.baseAddress, UInt64(buffer.count), Self.transient)
            }
            guard bound == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE,
                  sqlite3_changes(db) == 1 else { throw Self.unavailable }
        }
    }

    private func transaction<T>(_ operation: (OpaquePointer) throws -> T) throws -> T {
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
              sqlite3_busy_timeout(db, 100) == SQLITE_OK else { throw Self.unavailable }

        try execute("BEGIN IMMEDIATE", in: db)
        do {
            try prepareSchema(in: db)
            let result = try operation(db)
            try execute("COMMIT", in: db)
            return result
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private func prepareSchema(in db: OpaquePointer) throws {
        let version = try withStatement("PRAGMA user_version", in: db) { statement in
            guard sqlite3_step(statement) == SQLITE_ROW else { throw Self.unavailable }
            return sqlite3_column_int(statement, 0)
        }
        switch version {
        case 1: return
        case 0:
            // Only initialize an empty database. An unversioned database may belong to another format.
            try withStatement("SELECT 1 FROM sqlite_schema LIMIT 1", in: db) { statement in
                guard sqlite3_step(statement) == SQLITE_DONE else { throw Self.unavailable }
            }
            try execute("""
                CREATE TABLE settings (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    folder_bookmark BLOB,
                    preferred_direction TEXT NOT NULL CHECK (preferred_direction IN ('iphoneToMac', 'macToIPhone'))
                ) STRICT;
                INSERT INTO settings VALUES (1, NULL, 'iphoneToMac');
                PRAGMA user_version = 1;
                """, in: db)
        default:
            throw BackupError.storage("此版本无法读取本机配置，请更新 Memolight 后重试。")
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
