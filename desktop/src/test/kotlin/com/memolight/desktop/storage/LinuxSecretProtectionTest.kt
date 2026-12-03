package com.memolight.desktop.storage

import com.sun.jna.Platform
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.attribute.PosixFilePermissions
import java.security.GeneralSecurityException
import java.sql.DriverManager
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import org.junit.Assume.assumeTrue

class LinuxSecretProtectionTest {
    @Test
    fun persistedCiphertextAuthenticatesTheContextAndUsesFreshNonces() = withLinuxDirectory { directory ->
        val protection = desktopSecretProtection(directory)
        val first = protection.protect(SECRET, CONTEXT)
        val second = protection.protect(SECRET, CONTEXT)
        assertFalse(first.contentEquals(second))

        val reopened = desktopSecretProtection(directory)
        assertContentEquals(SECRET, reopened.unprotect(first, CONTEXT))
        assertFailsWith<GeneralSecurityException> { reopened.unprotect(first, "another relay".encodeToByteArray()) }
        assertFailsWith<GeneralSecurityException> { reopened.unprotect(first.copyOf(5), CONTEXT) }
        first[first.lastIndex] = (first.last().toInt() xor 1).toByte()
        assertFailsWith<GeneralSecurityException> { reopened.unprotect(first, CONTEXT) }

        assertEquals("rwx------", permissions(directory))
        assertEquals("rwx------", permissions(directory.resolve("private")))
        assertEquals("rw-------", permissions(key(directory)))
    }

    @Test
    fun missingOrCorruptKeyNeverReplacesEvidence() = withLinuxDirectory { directory ->
        val protection = desktopSecretProtection(directory)
        val ciphertext = protection.protect(SECRET, CONTEXT)
        val keyFile = key(directory)
        val changed = Files.readAllBytes(keyFile).also { it[0] = (it[0].toInt() xor 1).toByte() }
        Files.write(keyFile, changed)
        assertFailsWith<GeneralSecurityException> { protection.protect(SECRET, CONTEXT) }
        assertContentEquals(changed, Files.readAllBytes(keyFile))

        Files.delete(keyFile)
        assertFailsWith<GeneralSecurityException> { protection.unprotect(ciphertext, CONTEXT) }
        assertFalse(Files.exists(keyFile))
    }

    @Test
    fun refusesExposedKeyAndSymbolicLink() = withLinuxDirectory { directory ->
        val protection = desktopSecretProtection(directory)
        val ciphertext = protection.protect(SECRET, CONTEXT)
        val keyFile = key(directory)
        Files.setPosixFilePermissions(keyFile, PosixFilePermissions.fromString("rw-r--r--"))
        assertFailsWith<GeneralSecurityException> { protection.unprotect(ciphertext, CONTEXT) }
        assertEquals("rw-r--r--", permissions(keyFile))

        val original = Files.move(keyFile, directory.resolve("original"))
        Files.setPosixFilePermissions(original, PosixFilePermissions.fromString("rw-------"))
        Files.createSymbolicLink(keyFile, original)
        assertFailsWith<GeneralSecurityException> { protection.protect(SECRET, CONTEXT) }
        assertTrue(Files.isSymbolicLink(keyFile))
        assertTrue(Files.exists(original))
    }

    @Test
    fun sqliteUsesLinuxProtectionAndKeepsAnExistingExposedDirectoryUntouched() = withLinuxDirectory { directory ->
        val accessKey = "0123456789abcdef".repeat(4)
        val database = directory.resolve("settings.sqlite3")
        DesktopSettings(directory).saveRelay("relay.example.com", 443, accessKey)
        assertEquals(accessKey, DesktopSettings(directory).load().relayKey)
        DriverManager.getConnection("jdbc:sqlite:$database").use { connection ->
            connection.createStatement().use { statement ->
                statement.executeQuery("SELECT relay_credential FROM settings").use { rows ->
                    assertTrue(rows.next())
                    assertFalse(accessKey.encodeToByteArray().contentEquals(rows.getBytes(1)))
                }
            }
        }

        Files.setPosixFilePermissions(directory, PosixFilePermissions.fromString("rwxr-xr-x"))
        assertFailsWith<java.io.IOException> { DesktopSettings(directory).load() }
        assertEquals("rwxr-xr-x", permissions(directory))
        assertTrue(Files.exists(database))
    }

    @Test
    fun independentInstancesShareTheFirstPublishedKey() = withLinuxDirectory { directory ->
        val entered = CountDownLatch(2)
        val workers = Executors.newFixedThreadPool(2)
        try {
            val encrypted = List(2) {
                workers.submit<ByteArray> {
                    val protection = desktopSecretProtection(directory)
                    entered.countDown()
                    assertTrue(entered.await(5, TimeUnit.SECONDS))
                    protection.protect(SECRET, CONTEXT)
                }
            }.map { it.get(10, TimeUnit.SECONDS) }
            val reopened = desktopSecretProtection(directory)
            encrypted.forEach { assertContentEquals(SECRET, reopened.unprotect(it, CONTEXT)) }
            assertEquals(1L, Files.list(key(directory).parent).use { it.count() })
        } finally {
            workers.shutdownNow()
        }
    }

    private fun key(directory: Path): Path = directory.resolve("private/secret-key-v1.bin")

    private fun permissions(path: Path): String =
        PosixFilePermissions.toString(Files.getPosixFilePermissions(path))

    private fun withLinuxDirectory(action: (Path) -> Unit) {
        assumeTrue(Platform.isLinux())
        val directory = Files.createTempDirectory("memolight-linux-storage-")
        try {
            action(directory.resolve("memolight"))
        } finally {
            directory.toFile().deleteRecursively()
        }
    }

    private companion object {
        val SECRET = "example secret only".encodeToByteArray()
        val CONTEXT = "relay.example.com:443".encodeToByteArray()
    }
}
