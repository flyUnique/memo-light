package com.memolight.desktop.storage

import java.net.Inet6Address
import java.net.InetAddress
import java.net.UnknownHostException
import java.nio.file.Files
import java.nio.file.InvalidPathException
import java.nio.file.Path
import java.security.GeneralSecurityException
import java.sql.Connection
import java.sql.DriverManager
import java.sql.PreparedStatement
import java.sql.SQLException
import java.util.Locale

internal data class SavedSettings(
    val tailnetAddress: String = "",
    val relayHost: String = "",
    val relayPort: Int = 443,
    val relayKey: String = "",
    val folder: Path? = null,
    val folderIdentity: String? = null,
) {
    override fun toString(): String = "SavedSettings(tailnetConfigured=${tailnetAddress.isNotEmpty()}, " +
        "relayConfigured=${relayKey.isNotEmpty()}, folderConfigured=${folder != null})"
}

/** Stores workbench settings in the local application directory. All operations perform blocking I/O. */
internal class DesktopSettings(
    private val dataDirectory: Path,
    private val protection: SecretProtection = desktopSecretProtection(dataDirectory),
) {
    fun load(): SavedSettings = database { db ->
        val sql = "SELECT tailnet_address, relay_host, relay_port, relay_credential, backup_folder, backup_identity FROM settings WHERE id = 1"
        db.createStatement().use { statement ->
            statement.executeQuery(sql).use { row ->
                if (!row.next()) throw SQLException("Settings row missing")
                val host = row.getString("relay_host")
                val port = row.getInt("relay_port")
                val key = row.getBytes("relay_credential")?.let { encrypted ->
                    try {
                        val plain = protection.unprotect(encrypted, relayContext(host, port))
                        try {
                            plain.decodeToString(throwOnInvalidSequence = true).takeIf(RELAY_KEY::matches).orEmpty()
                        } finally {
                            plain.fill(0)
                        }
                    } catch (_: GeneralSecurityException) {
                        ""
                    } catch (_: java.nio.charset.CharacterCodingException) {
                        ""
                    }
                }.orEmpty()
                val folder = try {
                    row.getString("backup_folder")?.let(Path::of)?.takeIf(Path::isAbsolute)
                } catch (_: InvalidPathException) {
                    null
                }
                SavedSettings(row.getString("tailnet_address"), host, port, key, folder, row.getString("backup_identity"))
            }
        }
    }

    fun saveTailnet(address: String) {
        val host = requireNotNull(tailnetHost(address))
        update("UPDATE settings SET tailnet_address = ? WHERE id = 1") { it.setString(1, host) }
    }

    fun saveRelay(host: String, port: Int, accessKey: String) {
        val endpoint = requireNotNull(relayHost(host))
        require(port in 1..65535)
        val key = accessKey.trim()
        if (key.isEmpty()) {
            val saved = load()
            require(saved.relayHost == endpoint && saved.relayPort == port && saved.relayKey.isNotEmpty())
            return
        }
        require(RELAY_KEY.matches(key))
        val bytes = key.encodeToByteArray()
        val encrypted = try { protection.protect(bytes, relayContext(endpoint, port)) } finally { bytes.fill(0) }
        update("UPDATE settings SET relay_host = ?, relay_port = ?, relay_credential = ? WHERE id = 1") {
            it.setString(1, endpoint)
            it.setInt(2, port)
            it.setBytes(3, encrypted)
        }
    }

    fun saveFolder(path: Path, identity: String) {
        val folder = path.toAbsolutePath().normalize()
        require(Files.isDirectory(folder))
        update("UPDATE settings SET backup_folder = ?, backup_identity = ? WHERE id = 1") {
            it.setString(1, folder.toString())
            it.setString(2, identity)
        }
    }

    fun bindLegacyFolder(path: Path, identity: String) {
        update("UPDATE settings SET backup_identity = ? WHERE id = 1 AND backup_folder = ? AND backup_identity IS NULL") {
            it.setString(1, identity)
            it.setString(2, path.toString())
        }
    }

    private fun update(sql: String, bind: (PreparedStatement) -> Unit) {
        database { db ->
            db.prepareStatement(sql).use { statement ->
                bind(statement)
                if (statement.executeUpdate() != 1) throw SQLException("Settings row missing")
            }
        }
    }

    private fun <T> database(action: (Connection) -> T): T {
        prepareDesktopDataDirectory(dataDirectory)
        return DriverManager.getConnection("jdbc:sqlite:${dataDirectory.toAbsolutePath().resolve("settings.sqlite3")}").use {
            initialize(it)
            action(it)
        }
    }

    private fun initialize(db: Connection) {
        db.createStatement().use { statement ->
            statement.execute("PRAGMA busy_timeout = 5000")
            fun version(): Int = statement.executeQuery("PRAGMA user_version").use { rows ->
                if (!rows.next()) throw SQLException("Settings version is unavailable")
                rows.getInt(1)
            }
            fun hasIdentity() = statement.executeQuery(
                "SELECT 1 FROM pragma_table_info('settings') WHERE name = 'backup_identity'",
            ).use { it.next() }
            when (version()) {
                1 -> if (hasIdentity()) return
                0 -> Unit
                else -> throw GeneralSecurityException("Settings version unsupported")
            }
            statement.execute("BEGIN IMMEDIATE")
            try {
                when (version()) {
                    0 -> {
                        statement.execute(
                            """
                            CREATE TABLE settings (
                                id INTEGER PRIMARY KEY CHECK (id = 1),
                                tailnet_address TEXT NOT NULL DEFAULT '',
                                relay_host TEXT NOT NULL DEFAULT '',
                                relay_port INTEGER NOT NULL DEFAULT 443 CHECK (relay_port BETWEEN 1 AND 65535),
                                relay_credential BLOB,
                                backup_folder TEXT,
                                backup_identity TEXT
                            )
                            """.trimIndent(),
                        )
                        statement.executeUpdate("INSERT INTO settings(id) VALUES (1)")
                        statement.execute("PRAGMA user_version = 1")
                    }
                    1 -> if (!hasIdentity()) statement.executeUpdate("ALTER TABLE settings ADD COLUMN backup_identity TEXT")
                    else -> throw GeneralSecurityException("Settings version unsupported")
                }
                statement.execute("COMMIT")
            } catch (failure: Exception) {
                runCatching { statement.execute("ROLLBACK") }
                throw failure
            }
        }
    }

    companion object {
        fun tailnetHost(address: String): String? = cleanHost(address).takeIf {
            it.isEmpty() || isTailnetLiteral(it) || (it.endsWith(".ts.net") && isDomain(it))
        }

        fun relayHost(host: String): String? = cleanHost(host).takeIf {
            ipv4(it) != null || ipv6(it) != null || isDomain(it)
        }

        fun relayPort(port: String): Int? = port.toIntOrNull()?.takeIf { it in 1..65535 && port.all { c -> c in '0'..'9' } }

        val RELAY_KEY = Regex("[0-9a-fA-F]{64}")
        private val LABEL = Regex("[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?")
        private val IPV6 = Regex("[0-9a-f:.]+")
        private val DECIMAL = Regex("[0-9.]+")
        private val TAILNET_IPV6_PREFIX = byteArrayOf(0xfd.toByte(), 0x7a, 0x11, 0x5c, 0xa1.toByte(), 0xe0.toByte())

        private fun cleanHost(input: String): String {
            val host = input.trim().lowercase(Locale.ROOT).removeSuffix(".")
            return if (host.startsWith('[') && host.endsWith(']') && ':' in host) host.substring(1, host.lastIndex)
            else host
        }

        private fun isDomain(host: String): Boolean =
            host.length in 1..253 && !DECIMAL.matches(host) && host.split('.').all(LABEL::matches)

        private fun ipv4(host: String): List<Int>? {
            val parts = host.split('.')
            if (parts.size != 4) return null
            return parts.map { part ->
                part.toIntOrNull()?.takeIf { it in 0..255 && it.toString() == part } ?: return null
            }
        }

        private fun ipv6(host: String): ByteArray? {
            if (host.length > 45 || ':' !in host || !IPV6.matches(host)) return null
            return try { (InetAddress.getByName(host) as? Inet6Address)?.address } catch (_: UnknownHostException) { null }
        }

        private fun isTailnetLiteral(host: String): Boolean {
            ipv4(host)?.let { return it[0] == 100 && it[1] in 64..127 }
            return ipv6(host)?.let { address ->
                TAILNET_IPV6_PREFIX.indices.all { address[it] == TAILNET_IPV6_PREFIX[it] }
            } ?: false
        }

        private fun relayContext(host: String, port: Int) = "memolight.windows.relay/v1\n$host\n$port".encodeToByteArray()
    }
}
