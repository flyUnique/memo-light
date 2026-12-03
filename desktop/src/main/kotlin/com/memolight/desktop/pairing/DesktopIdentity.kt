package com.memolight.desktop.pairing

import com.memolight.desktop.storage.LinuxFiles
import com.memolight.desktop.storage.SecretProtection
import com.memolight.desktop.storage.desktopSecretProtection
import com.memolight.desktop.storage.prepareDesktopDataDirectory
import com.sun.jna.Platform
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.math.BigInteger
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.nio.file.FileAlreadyExistsException
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.Path
import java.nio.file.StandardOpenOption.WRITE
import java.security.GeneralSecurityException
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.Signature
import java.security.cert.X509Certificate
import java.security.interfaces.ECPrivateKey
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.time.Instant
import java.time.temporal.ChronoUnit
import java.util.Date
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import javax.security.auth.x500.X500Principal
import org.bouncycastle.cert.jcajce.JcaX509CertificateConverter
import org.bouncycastle.cert.jcajce.JcaX509v3CertificateBuilder
import org.bouncycastle.operator.OperatorCreationException
import org.bouncycastle.operator.jcajce.JcaContentSignerBuilder

private const val IDENTITY_FILE = "identity-v1.bin"
private const val ALIAS = "memolight"
private const val MAX_IDENTITY_SIZE = 64 * 1024
private const val SIGNATURE = "SHA256withECDSA"
private val password = charArrayOf()
private val identityTag = "MLID1\n".encodeToByteArray()
private val identityPurpose = "Memolight Windows pairing identity v1".encodeToByteArray()

/** The persisted TLS identity uses the current desktop user's secret protection. */
internal class DesktopIdentity(val context: SSLContext, val fingerprint: ByteArray) {
    companion object {
        fun load(directory: Path, protection: SecretProtection = desktopSecretProtection(directory)): DesktopIdentity {
            try {
                prepareDesktopDataDirectory(directory)
                val destination = directory.resolve(IDENTITY_FILE)
                if (Files.notExists(destination, NOFOLLOW_LINKS)) create(directory, destination, protection)
                if (!Files.isRegularFile(destination, NOFOLLOW_LINKS)) throw IOException("Invalid pairing identity")
                if (Platform.isLinux()) LinuxFiles.checkPrivateFile(destination)
                val encoded = Files.newInputStream(destination, NOFOLLOW_LINKS).use {
                    it.readNBytes(MAX_IDENTITY_SIZE + 1)
                }
                if (encoded.size !in (identityTag.size + 1)..MAX_IDENTITY_SIZE ||
                    !encoded.copyOf(identityTag.size).contentEquals(identityTag)) {
                    throw IOException("Invalid pairing identity")
                }
                val clear = protection.unprotect(encoded.copyOfRange(identityTag.size, encoded.size), identityPurpose)
                return try {
                    readStore(clear)
                } finally {
                    clear.fill(0)
                }
            } catch (error: GeneralSecurityException) {
                throw IOException("Invalid pairing identity", error)
            } catch (error: OperatorCreationException) {
                throw IOException("Could not create pairing identity", error)
            } catch (error: RuntimeException) {
                throw IOException("Could not access pairing identity", error)
            }
        }

        private fun create(directory: Path, destination: Path, protection: SecretProtection) {
            val random = SecureRandom()
            val keys = KeyPairGenerator.getInstance("EC").apply {
                initialize(ECGenParameterSpec("secp256r1"), random)
            }.generateKeyPair()
            val now = Instant.now()
            val subject = X500Principal("CN=Memolight")
            val certificate = JcaX509CertificateConverter().getCertificate(
                JcaX509v3CertificateBuilder(
                    subject, BigInteger(128, random).setBit(127),
                    Date.from(now.minus(1, ChronoUnit.DAYS)), Date.from(now.plus(3650, ChronoUnit.DAYS)),
                    subject, keys.public,
                ).build(JcaContentSignerBuilder(SIGNATURE).build(keys.private)),
            )
            val store = KeyStore.getInstance("PKCS12").apply {
                load(null, password)
                setKeyEntry(ALIAS, keys.private, password, arrayOf(certificate))
            }
            val clear = ByteArrayOutputStream().apply { store.store(this, password) }.toByteArray()
            val encrypted = try {
                protection.protect(clear, identityPurpose)
            } finally {
                clear.fill(0)
            }
            val temporary = Files.createTempFile(directory, ".identity-", ".part")
            try {
                FileChannel.open(temporary, WRITE).use { channel ->
                    val bytes = ByteBuffer.wrap(identityTag + encrypted)
                    while (bytes.hasRemaining()) channel.write(bytes)
                    channel.force(true)
                }
                // A hard link publishes the flushed file without replacing a concurrently created identity.
                try {
                    Files.createLink(destination, temporary)
                    if (Platform.isLinux()) LinuxFiles.syncDirectory(directory)
                } catch (_: FileAlreadyExistsException) {
                    // The process that lost publication reads the existing identity below.
                }
            } finally {
                Files.deleteIfExists(temporary)
            }
        }

        private fun readStore(bytes: ByteArray): DesktopIdentity {
            val store = KeyStore.getInstance("PKCS12").apply {
                bytes.inputStream().use { load(it, password) }
            }
            val entry = store.getEntry(ALIAS, KeyStore.PasswordProtection(password)) as? KeyStore.PrivateKeyEntry
                ?: throw IOException("Invalid pairing identity")
            val certificate = entry.certificate as? X509Certificate ?: throw IOException("Invalid pairing identity")
            val privateKey = entry.privateKey as? ECPrivateKey ?: throw IOException("Invalid pairing identity")
            val publicKey = certificate.publicKey as? ECPublicKey ?: throw IOException("Invalid pairing identity")
            if (store.size() != 1 || certificate.subjectX500Principal != certificate.issuerX500Principal ||
                privateKey.params.order.bitLength() != 256 || publicKey.params.order != privateKey.params.order) {
                throw IOException("Invalid pairing identity")
            }
            certificate.checkValidity()
            certificate.verify(publicKey)
            val signature = Signature.getInstance(SIGNATURE)
            signature.initSign(privateKey)
            signature.update(identityPurpose)
            val proof = signature.sign()
            signature.initVerify(publicKey)
            signature.update(identityPurpose)
            if (!signature.verify(proof)) throw IOException("Invalid pairing identity")
            val managers = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm()).apply {
                init(store, password)
            }
            val context = SSLContext.getInstance("TLSv1.3").apply { init(managers.keyManagers, null, null) }
            return DesktopIdentity(context, MessageDigest.getInstance("SHA-256").digest(certificate.encoded))
        }
    }
}
