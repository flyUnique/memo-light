package com.memolight.protocol

import java.net.InetAddress
import java.net.InetSocketAddress
import java.nio.file.Files
import java.nio.file.Path
import java.security.KeyStore
import java.security.MessageDigest
import java.time.Instant
import java.util.Base64
import java.util.UUID
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue
import kotlinx.coroutines.runBlocking

class LanPairingTest {
    @Test
    fun tlsPinAndBothReadyMessagesAreRequired() = certificate { context, fingerprint ->
        withPeer(context, { wire ->
            val hello = wire.control()
            assertEquals("hello", hello.name)
            assertEquals(3, hello.integer("version"))
            assertEquals(32, Base64.getDecoder().decode(hello.string("token")).size)
            wire.send(Control.decode("""{"accepted":{"version":3}}"""))
            assertTrue(wire.control().boolean("requiresBatch"))
            wire.send(Control.decode("""{"ready":{"requiresBatch":true}}"""))
        }) { endpoint ->
            LanConnection().use { connection ->
                connection.join(invitation(fingerprint), endpoint)
                connection.approve()
            }
        }
    }

    @Test
    fun aCertificateMismatchPreventsSendingTheCredential() = certificate { context, _ ->
        withPeer(context, { wire ->
            assertFailsWith<java.io.IOException> { wire.control() }
        }) { endpoint ->
            LanConnection().use { connection ->
                val error = assertFailsWith<PairingException> {
                    connection.join(invitation(ByteArray(32)), endpoint)
                }
                assertEquals(PairingFailure.IDENTITY, error.failure)
            }
        }
    }

    @Test
    fun crossedOffersRemainRecoverableOnTheSameConnection() = certificate { context, fingerprint ->
        withPeer(context, { wire ->
            assertEquals("hello", wire.control().name)
            wire.send(Control.decode("""{"accepted":{"version":3}}"""))
            assertEquals("ready", wire.control().name)
            wire.send(Control.decode("""{"ready":{"requiresBatch":true}}"""))

            val android = wire.control().string("id")
            val mac = UUID.randomUUID().toString()
            wire.send(Control.decode("""{"offerBatch":{"id":"$mac","total":1}}"""))
            wire.control().check("batchBusy", mac)
            wire.send(Control.decode("""{"batchBusy":{"id":"$android"}}"""))

            val retry = wire.control().string("id")
            wire.send(Control.decode("""{"batchDecision":{"id":"$retry","accepted":false}}"""))
        }) { endpoint ->
            runBlocking {
                LanConnection().use { connection ->
                    connection.join(invitation(fingerprint), endpoint)
                    connection.approve()
                    val unused = object : BackupLibrary {
                        override fun contains(photo: BackupPhoto): Boolean = error("Unexpected lookup")
                        override fun store(photo: BackupPhoto, body: (java.io.OutputStream) -> Unit): Boolean =
                            error("Unexpected commit")
                    }
                    BackupSession(connection, this, unused, { error("Offers collided") }, { _, _ -> }, {}).use { session ->
                        session.start()
                        val prepare: (Int, () -> Unit) -> PreparedPhoto = { _, _ -> error("Batch was never accepted") }
                        assertEquals(SendResult.Busy, session.send(1, prepare) {})
                        assertEquals(SendResult.Declined, session.send(1, prepare) {})
                    }
                }
            }
        }
    }

    private fun invitation(fingerprint: ByteArray): LanInvitation {
        val encoder = Base64.getEncoder()
        return LanInvitation.parse(
            "memolight-backup:1:00112233-4455-6677-8899-AABBCCDDEEFF:" +
                encoder.encodeToString(ByteArray(32) { 1 }) + ":" +
                encoder.encodeToString(fingerprint) + ":" + Instant.now().plusSeconds(120).epochSecond,
        )
    }

    private fun withPeer(context: SSLContext, server: (Wire) -> Unit, client: (InetSocketAddress) -> Unit) {
        val loopback = InetAddress.getByName("127.0.0.1")
        val workers = Executors.newSingleThreadExecutor()
        try {
            (context.serverSocketFactory.createServerSocket(0, 1, loopback) as SSLServerSocket).use { listener ->
                val serverResult = workers.submit {
                    (listener.accept() as SSLSocket).use { socket ->
                        socket.soTimeout = 5000
                        server(Wire(socket.inputStream, socket.outputStream))
                    }
                }
                client(InetSocketAddress(loopback, listener.localPort))
                serverResult.get(8, TimeUnit.SECONDS)
            }
        } finally {
            workers.shutdownNow()
        }
    }

    private fun certificate(test: (SSLContext, ByteArray) -> Unit) {
        val path = Files.createTempDirectory("memolight-cert")
        try {
            val file = path.resolve("fixture.p12")
            val password = "test-fixture".toCharArray()
            val keytool = Path.of(System.getProperty("java.home"), "bin", "keytool").toString()
            val process = ProcessBuilder(
                keytool, "-genkeypair", "-alias", "fixture", "-dname", "CN=Test", "-keyalg", "EC",
                "-storetype", "PKCS12", "-keystore", file.toString(), "-storepass", String(password),
            ).redirectErrorStream(true).start()
            try {
                assertTrue(process.waitFor(15, TimeUnit.SECONDS))
                assertEquals(0, process.exitValue())
            } finally {
                if (process.isAlive) process.destroyForcibly()
            }
            val store = KeyStore.getInstance("PKCS12").apply {
                Files.newInputStream(file).use { load(it, password) }
            }
            val keys = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm()).apply { init(store, password) }
            val context = SSLContext.getInstance("TLSv1.3").apply { init(keys.keyManagers, null, null) }
            test(context, MessageDigest.getInstance("SHA-256").digest(store.getCertificate("fixture").encoded))
        } finally {
            path.toFile().deleteRecursively()
        }
    }
}
