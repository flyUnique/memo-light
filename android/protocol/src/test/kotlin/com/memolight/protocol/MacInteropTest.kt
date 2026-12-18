package com.memolight.protocol

import java.io.File
import java.io.IOException
import java.io.OutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.file.Files
import java.security.KeyStore
import java.security.MessageDigest
import java.security.cert.CertificateFactory
import java.time.Clock
import java.time.Duration
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocketFactory
import javax.net.ssl.TrustManagerFactory
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout

class MacInteropTest {
    @Test
    fun exchangesBatchesWithTheSwiftMacHost() = runBlocking {
        val directory = System.getenv("MEMOLIGHT_ANDROID_INTEROP_DIR") ?: return@runBlocking
        val sample = File(requireNotNull(System.getenv("MEMOLIGHT_ANDROID_INTEROP_PHOTO")))
        val hint = File(directory, "invitation")
        withTimeout(60_000) { while (!hint.isFile) delay(50) }
        val (code, port) = hint.readLines()
        val photo = BackupPhoto(checksum(sample), sample.length(), sample.name)
        val received = CompletableDeferred<BatchProgress>()
        val output = Files.createTempFile("memolight-client", ".jpg").toFile()
        try {
            val skew = if (System.getenv("MEMOLIGHT_INTEROP_FAST_CLOCK") == "1") Duration.ofMinutes(5) else Duration.ZERO
            val clock = Clock.offset(Clock.systemUTC(), skew)
            val nearby = if (System.getenv("MEMOLIGHT_ANDROID_INTEROP_CHANNEL") == "nearby") {
                NearbyOffer.parseForJoin(code.encodeToByteArray(), clock.instant())
            } else null
            val invitation = if (nearby == null) LanInvitation.parseForJoin(code, clock.instant()) else null
            val loopback = InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1))
            val endpoint = InetSocketAddress(loopback, port.toInt())
            val relayTrust = if (invitation?.channel == PairingChannel.RELAY) relayTrust() else null
            if (relayTrust != null && invitation != null) {
                val wrongHost = LanInvitation.parse(code.replace("|relay|localhost|", "|relay|127.0.0.1|"))
                val wrongTicket = LanInvitation.parse(code.substringBeforeLast('|') + "|" +
                    java.util.Base64.getEncoder().encodeToString(ByteArray(32)))
                assertEquals(PairingFailure.RELAY, assertFailsWith<PairingException> {
                    LanConnection().use { it.join(invitation) }
                }.failure)
                assertEquals(PairingFailure.RELAY, assertFailsWith<PairingException> {
                    LanConnection(relayTrust, null).use { it.join(wrongHost) }
                }.failure)
                assertEquals(PairingFailure.INVALID_CODE, assertFailsWith<PairingException> {
                    LanConnection(relayTrust, null).use { it.join(wrongTicket) }
                }.failure)
            }
            val directOverride = loopback.takeIf { invitation?.channel == PairingChannel.TAILSCALE }
            LanConnection(relayTrust, directOverride, clock = clock).use { client ->
                if (nearby != null) {
                    val verification = client.joinNearby(nearby, endpoint) {
                        val socket = Socket()
                        object : NearbyStream {
                            override val inputStream get() = socket.getInputStream()
                            override val outputStream get() = socket.getOutputStream()
                            override fun connect() = socket.connect(endpoint, PAIRING_TIMEOUT_MS)
                            override fun close() = socket.close()
                        }
                    }
                    assertTrue(Regex("[0-9A-F]{4}(?:-[0-9A-F]{4}){3}").matches(verification))
                } else {
                    client.join(requireNotNull(invitation), endpoint)
                }
                client.approve()
                val library = object : BackupLibrary {
                    override fun contains(photo: BackupPhoto) = false
                    override fun store(photo: BackupPhoto, body: (OutputStream) -> Unit): Boolean {
                        output.outputStream().use(body)
                        if (checksum(output) != photo.digest || output.length() != photo.byteCount) {
                            throw PhotoException(PhotoFailure.INTEGRITY)
                        }
                        return true
                    }
                }
                BackupSession(client, this, library, { if (it == 1) ReceiveDecision.ACCEPT else ReceiveDecision.DECLINE }, { progress, finished ->
                    if (finished) received.complete(progress)
                }, { received.completeExceptionally(IOException("Mac disconnected before sending its batch")) }).use { session ->
                    session.start()
                    fun prepare(index: Int, checkActive: () -> Unit): PreparedPhoto {
                        assertEquals(0, index)
                        checkActive()
                        val file = Files.createTempFile("memolight-source", ".jpg").toFile()
                        sample.copyTo(file, overwrite = true)
                        return PreparedPhoto(photo, file)
                    }
                    assertEquals(SendResult.Declined, session.send(2, ::prepare) {})
                    val outgoing = session.send(1, ::prepare) {}
                    assertEquals(1, (outgoing as SendResult.Completed).progress.stored)
                    assertEquals(1, withTimeout(60_000) { received.await() }.stored)
                    assertEquals(photo.digest, checksum(output))
                    val replay = session.send(1, ::prepare) {}
                    assertEquals(1, (replay as SendResult.Completed).progress.skipped)
                    assertTrue(replay.progress.stored == 0)
                    println("Mac and Kotlin stored one verified photo in each direction. The replay was skipped.")
                }
            }
        } finally {
            output.delete()
        }
    }
}

internal fun relayTrust(): SSLSocketFactory {
    val certificate = File(requireNotNull(System.getenv("MEMOLIGHT_TEST_RELAY_CA"))).inputStream().use {
        CertificateFactory.getInstance("X.509").generateCertificate(it)
    }
    val roots = KeyStore.getInstance(KeyStore.getDefaultType()).apply {
        load(null, null)
        setCertificateEntry("interop-ca", certificate)
    }
    val trust = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm()).apply { init(roots) }
    return SSLContext.getInstance("TLS").apply { init(null, trust.trustManagers, null) }.socketFactory
}

internal fun checksum(file: File): String {
    val digest = MessageDigest.getInstance("SHA-256")
    file.inputStream().use { input ->
        val bytes = ByteArray(PHOTO_CHUNK_SIZE)
        while (true) {
            val count = input.read(bytes)
            if (count < 0) break
            digest.update(bytes, 0, count)
        }
    }
    return digest.digest().joinToString("") { "%02x".format(it) }
}
