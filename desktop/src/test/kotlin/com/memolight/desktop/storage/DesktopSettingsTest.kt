package com.memolight.desktop.storage

import com.sun.jna.Platform
import java.nio.file.Files
import java.security.GeneralSecurityException
import java.security.SecureRandom
import java.sql.DriverManager
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import org.junit.Assume.assumeTrue
import kotlin.io.path.createTempDirectory
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class DesktopSettingsTest {
    @Test
    fun nativeDpapiAuthenticatesTheWindowsUserAndEndpointContext() {
        assumeTrue(Platform.isWindows())
        val secret = "generated test value".encodeToByteArray()
        val context = "test endpoint".encodeToByteArray()
        val encrypted = WindowsDpapi.protect(secret, context)
        assertContentEquals(secret, WindowsDpapi.unprotect(encrypted, context))
        assertFailsWith<GeneralSecurityException> {
            WindowsDpapi.unprotect(encrypted, "other endpoint".encodeToByteArray())
        }
    }

    @Test
    fun channelsAndFolderPersistWithoutWritingPlaintext() = inTestDirectory { directory ->
        val protection = TestProtection()
        val source = DesktopSettings(directory, protection)
        val key = "ab".repeat(32)
        val folder = Files.createDirectory(directory.resolve("照片"))
        source.saveTailnet("100.92.3.4")
        source.saveRelay("RELAY.EXAMPLE.TEST.", 9443, key)
        source.saveFolder(folder, "volume-directory")

        val reopened = DesktopSettings(directory, protection)
        assertEquals(SavedSettings("100.92.3.4", "relay.example.test", 9443, key, folder, "volume-directory"), reopened.load())
        assertFalse(Files.readAllBytes(directory.resolve("settings.sqlite3")).decodeToString().contains(key))
        assertFalse(reopened.load().toString().contains(key))
        reopened.saveRelay("relay.example.test", 9443, "")
        assertEquals(key, reopened.load().relayKey)
        assertFailsWith<IllegalArgumentException> { reopened.saveRelay("relay.example.test", 9444, "") }
        assertEquals(9443, reopened.load().relayPort)
    }

    @Test
    fun existingSettingsKeepTheirPathAndCanBindOnceWithoutReplacingAnotherChoice() = inTestDirectory { directory ->
        val settings = DesktopSettings(directory, TestProtection())
        val folder = Files.createDirectory(directory.resolve("library"))
        settings.saveFolder(folder, "previous")
        val database = "jdbc:sqlite:" + directory.resolve("settings.sqlite3")
        DriverManager.getConnection(database).use { it.createStatement().use { sql ->
            sql.executeUpdate("ALTER TABLE settings DROP COLUMN backup_identity")
        } }
        assertEquals(SavedSettings(folder = folder), settings.load())
        settings.bindLegacyFolder(folder, "verified")
        assertEquals("verified", settings.load().folderIdentity)
        settings.saveFolder(directory, "chosen")
        assertFailsWith<java.sql.SQLException> { settings.bindLegacyFolder(folder, "late") }
        assertEquals(SavedSettings(folder = directory, folderIdentity = "chosen"), settings.load())
    }

    @Test
    fun independentConcurrentSavesPreserveBothChanges() = inTestDirectory { directory ->
        val protection = TestProtection()
        val start = CountDownLatch(1)
        val workers = Executors.newFixedThreadPool(2)
        val key = "34".repeat(32)
        try {
            val tailnet = workers.submit {
                assertTrue(start.await(5, TimeUnit.SECONDS))
                DesktopSettings(directory, protection).saveTailnet("pc.example.ts.net")
            }
            val relay = workers.submit {
                assertTrue(start.await(5, TimeUnit.SECONDS))
                DesktopSettings(directory, protection).saveRelay("relay.example.test", 443, key)
            }
            start.countDown()
            tailnet.get(10, TimeUnit.SECONDS)
            relay.get(10, TimeUnit.SECONDS)
            val saved = DesktopSettings(directory, protection).load()
            assertEquals("pc.example.ts.net", saved.tailnetAddress)
            assertEquals(key, saved.relayKey)
        } finally {
            workers.shutdownNow()
        }
    }

    @Test
    fun tamperingWithEndpointDoesNotUnlockCredentialOrDiscardOtherSettings() = inTestDirectory { directory ->
        val protection = TestProtection()
        val settings = DesktopSettings(directory, protection)
        val key = "56".repeat(32)
        settings.saveTailnet("100.64.0.8")
        settings.saveRelay("relay.example.test", 443, key)
        DriverManager.getConnection("jdbc:sqlite:${directory.resolve("settings.sqlite3")}").use { database ->
            database.createStatement().use { it.executeUpdate("UPDATE settings SET relay_port = 9443") }
        }
        val saved = settings.load()
        assertEquals(9443, saved.relayPort)
        assertEquals("", saved.relayKey)
        assertEquals("100.64.0.8", saved.tailnetAddress)
        assertFailsWith<IllegalArgumentException> { settings.saveRelay("relay.example.test", 9443, "") }
        settings.saveRelay("relay.example.test", 9443, key)
        assertEquals(key, settings.load().relayKey)
    }

    @Test
    fun incompatibleDatabaseVersionIsPreserved() = inTestDirectory { directory ->
        val url = "jdbc:sqlite:${directory.resolve("settings.sqlite3")}"
        DriverManager.getConnection(url).use { database ->
            database.createStatement().use { it.execute("PRAGMA user_version = 7") }
        }
        assertFailsWith<GeneralSecurityException> { DesktopSettings(directory, TestProtection()).saveTailnet("100.64.0.8") }
        DriverManager.getConnection(url).use { database ->
            database.createStatement().use { statement ->
                statement.executeQuery("PRAGMA user_version").use { row ->
                    assertTrue(row.next())
                    assertEquals(7, row.getInt(1))
                }
            }
        }
    }

    private class TestProtection : SecretProtection {
        private val key = SecretKeySpec(ByteArray(32) { it.toByte() }, "AES")

        override fun protect(bytes: ByteArray, context: ByteArray): ByteArray {
            val iv = ByteArray(12).also(SecureRandom()::nextBytes)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(128, iv))
            cipher.updateAAD(context)
            return iv + cipher.doFinal(bytes)
        }

        override fun unprotect(bytes: ByteArray, context: ByteArray): ByteArray {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, bytes, 0, 12))
            cipher.updateAAD(context)
            return cipher.doFinal(bytes, 12, bytes.size - 12)
        }
    }

    private fun inTestDirectory(action: (java.nio.file.Path) -> Unit) {
        val directory = createTempDirectory("memolight-windows-settings-")
        try { action(directory) } finally { directory.toFile().deleteRecursively() }
    }
}
