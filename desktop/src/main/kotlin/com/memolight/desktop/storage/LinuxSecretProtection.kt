package com.memolight.desktop.storage

import java.io.IOException
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.Path
import java.nio.file.StandardOpenOption.WRITE
import java.security.GeneralSecurityException
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/** Keeps the local encryption key separate from encrypted settings and pairing identity. */
internal class LinuxSecretProtection(dataDirectory: Path) : SecretProtection {
    private val dataDirectory = dataDirectory.toAbsolutePath().normalize()
    private val keyDirectory = this.dataDirectory.resolve("private")
    private val keyFile = keyDirectory.resolve("secret-key-v1.bin")

    override fun protect(bytes: ByteArray, context: ByteArray): ByteArray {
        val nonce = ByteArray(NONCE_SIZE).also(random::nextBytes)
        return withKey(create = true) { key ->
            byteArrayOf(VERSION) + nonce + cipher(Cipher.ENCRYPT_MODE, key, nonce, context).doFinal(bytes)
        }
    }

    override fun unprotect(bytes: ByteArray, context: ByteArray): ByteArray {
        if (bytes.size < 1 + NONCE_SIZE + TAG_BITS / 8 || bytes[0] != VERSION) {
            throw GeneralSecurityException("Invalid local protected secret")
        }
        val nonce = bytes.copyOfRange(1, 1 + NONCE_SIZE)
        return withKey(create = false) { key ->
            cipher(Cipher.DECRYPT_MODE, key, nonce, context).doFinal(bytes, 1 + NONCE_SIZE, bytes.size - 1 - NONCE_SIZE)
        }
    }

    private fun cipher(mode: Int, key: ByteArray, nonce: ByteArray, context: ByteArray): Cipher =
        Cipher.getInstance("AES/GCM/NoPadding").apply {
            init(mode, SecretKeySpec(key, "AES"), GCMParameterSpec(TAG_BITS, nonce))
            updateAAD(context)
        }

    private inline fun <T> withKey(create: Boolean, action: (ByteArray) -> T): T {
        val key = try {
            if (create) {
                LinuxFiles.createPrivateDirectory(dataDirectory)
                LinuxFiles.createPrivateDirectory(keyDirectory)
                if (Files.notExists(keyFile, NOFOLLOW_LINKS)) createKey()
            } else {
                LinuxFiles.checkPrivateDirectory(dataDirectory)
                LinuxFiles.checkPrivateDirectory(keyDirectory)
            }
            readKey()
        } catch (_: IOException) {
            throw GeneralSecurityException("Could not access the local secret key")
        } catch (_: SecurityException) {
            throw GeneralSecurityException("Could not access the local secret key")
        } catch (_: LinkageError) {
            throw GeneralSecurityException("Local secret protection unavailable")
        }
        return try {
            action(key)
        } finally {
            key.fill(0)
        }
    }

    private fun readKey(): ByteArray {
        LinuxFiles.checkPrivateFile(keyFile)
        val encoded = Files.newInputStream(keyFile, NOFOLLOW_LINKS).use { it.readNBytes(KEY_SIZE + DIGEST_SIZE + 1) }
        try {
            if (encoded.size != KEY_SIZE + DIGEST_SIZE ||
                !MessageDigest.isEqual(checksum(encoded), encoded.copyOfRange(KEY_SIZE, encoded.size))
            ) throw GeneralSecurityException("Invalid local secret key")
            return encoded.copyOf(KEY_SIZE)
        } finally {
            encoded.fill(0)
        }
    }

    private fun createKey() {
        val temporary = Files.createTempFile(keyDirectory, ".secret-key-", ".part", LinuxFiles.privateFilePermissions)
        val key = ByteArray(KEY_SIZE).also(random::nextBytes)
        try {
            FileChannel.open(temporary, WRITE, NOFOLLOW_LINKS).use { channel ->
                val bytes = ByteBuffer.allocate(KEY_SIZE + DIGEST_SIZE)
                try {
                    bytes.put(key).put(checksum(key)).flip()
                    while (bytes.hasRemaining()) channel.write(bytes)
                    channel.force(true)
                } finally {
                    bytes.array().fill(0)
                }
            }
            if (LinuxFiles.moveExclusive(temporary, keyFile)) {
                LinuxFiles.syncDirectory(keyDirectory)
                LinuxFiles.syncDirectory(dataDirectory)
            }
        } finally {
            key.fill(0)
            Files.deleteIfExists(temporary)
        }
    }

    private fun checksum(key: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").run {
        update(key, 0, KEY_SIZE)
        digest()
    }

    private companion object {
        const val VERSION: Byte = 1
        const val NONCE_SIZE = 12
        const val TAG_BITS = 128
        const val KEY_SIZE = 32
        const val DIGEST_SIZE = 32
        val random = SecureRandom()
    }
}
