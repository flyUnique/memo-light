package com.memolight.protocol

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.OutputStream
import java.io.RandomAccessFile
import java.net.InetAddress
import java.net.InetSocketAddress
import java.nio.file.Files
import java.nio.file.Path
import java.security.KeyStore
import java.security.MessageDigest
import java.time.Instant
import java.util.Base64
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

class LanPairingTest {
    @Test
    fun tlsPinAndBothReadyMessagesAreRequired() = withTestIdentity { context, fingerprint ->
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
    fun aCertificateMismatchPreventsSendingTheCredential() = withTestIdentity { context, _ ->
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
    fun crossedOffersRemainRecoverableOnTheSameConnection() = withTestIdentity { context, fingerprint ->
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

    @Test
    fun abortedPhotoLeavesTheNextBatchAligned() = withTestIdentity { context, fingerprint ->
        val full = ByteArray(PHOTO_CHUNK_SIZE) { it.toByte() }
        val tail = byteArrayOf(5, 6, 7)
        val photo = BackupPhoto("a".repeat(64), (full.size + tail.size).toLong(), "photo.jpg")
        withPeer(context, { wire ->
            assertEquals("hello", wire.control().name)
            wire.send(Control.decode("""{"accepted":{"version":3}}"""))
            assertEquals("ready", wire.control().name)
            wire.send(Control.decode("""{"ready":{"requiresBatch":true}}"""))

            val busyOffer = UUID.randomUUID().toString()
            wire.send(Control.of("offerBatch", "id" to JsonPrimitive(busyOffer), "total" to JsonPrimitive(2)))
            wire.control().check("batchBusy", busyOffer)

            for (abort in listOf(true, false)) {
                val offer = UUID.randomUUID().toString()
                wire.send(Control.of("offerBatch", "id" to JsonPrimitive(offer), "total" to JsonPrimitive(1)))
                val decision = wire.control()
                decision.check("batchDecision", offer)
                assertTrue(decision.boolean("accepted"))

                val item = UUID.randomUUID().toString()
                wire.send(Control.of("commit", "id" to JsonPrimitive(item), "photo" to photo.json()))
                wire.send(full, full.size)
                if (abort) {
                    wire.send(Control.of("abortBody", "id" to JsonPrimitive(item)))
                    val result = wire.control()
                    result.check("itemError", item)
                    assertEquals(PhotoFailure.SOURCE, PhotoFailure.fromReply(result))
                } else {
                    wire.send(tail, tail.size)
                    wire.send(Control.of("endBody", "id" to JsonPrimitive(item)))
                    val result = wire.control()
                    result.check("committed", item)
                    assertEquals("stored", result.string("result"))
                }

                val finish = UUID.randomUUID().toString()
                wire.send(Control.of("finishBatch", "id" to JsonPrimitive(finish), "failed" to JsonPrimitive(if (abort) 1 else 0)))
                wire.control().check("batchFinished", finish)
            }
        }) { endpoint ->
            runBlocking {
                LanConnection().use { connection ->
                    connection.join(invitation(fingerprint), endpoint)
                    connection.approve()
                    val received = CompletableDeferred<ByteArray>()
                    val finished = CompletableDeferred<BatchProgress>()
                    val memory = object : BackupLibrary {
                        override fun contains(photo: BackupPhoto): Boolean = error("Unexpected lookup")
                        override fun store(photo: BackupPhoto, body: (OutputStream) -> Unit): Boolean {
                            val output = ByteArrayOutputStream()
                            body(output)
                            received.complete(output.toByteArray())
                            return true
                        }
                    }
                    BackupSession(connection, this, memory, { if (it == 2) ReceiveDecision.BUSY else ReceiveDecision.ACCEPT }, { progress, done ->
                        if (done && progress.stored == 1) finished.complete(progress)
                    }, {}).use { session ->
                        session.start()
                        withTimeout(5_000) {
                            assertEquals(0, finished.await().failed)
                            assertContentEquals(full + tail, received.await())
                        }
                    }
                }
            }
        }
    }

    @Test
    fun preparesTheNextGroupDuringUploadAndDefersRepeatProbesUntilAfterCommit() = withTestIdentity { context, fingerprint ->
        val files = Files.createTempDirectory("memolight-probes").toFile()
        val firstBodyReceived = CountDownLatch(1)
        val nextGroupReady = CountDownLatch(1)
        val largeProbeReceived = CountDownLatch(1)
        val largePhotoSize = 8L * 1024 * 1024 + 1
        try {
            withPeer(context, { wire ->
                acceptBatch(wire, 6)
                val probes = List(3) { wire.control() }
                assertEquals(List(3) { "probe" }, probes.map { it.name })
                assertEquals(listOf('a', 'b', 'c'), probes.map { BackupPhoto.decode(it).digest.first() })
                wire.send(probes[0].reply("presence", "result" to JsonPrimitive("missing")))
                wire.send(probes[1].reply("itemError", "failure" to JsonObject(mapOf("code" to JsonPrimitive("corruptBackup")))))
                wire.send(probes[2].reply("presence", "result" to JsonPrimitive("alreadyPresent")))

                val commit = wire.control()
                assertEquals("commit", commit.name)
                assertEquals("photo-0.jpg", BackupPhoto.decode(commit).displayName)
                val body = assertIs<Frame.Bytes>(wire.read())
                assertContentEquals(byteArrayOf(0), body.data.copyOf(body.length))
                wire.control().check("endBody", commit.string("id"))
                firstBodyReceived.countDown()
                assertTrue(nextGroupReady.await(5, TimeUnit.SECONDS))
                wire.send(commit.reply("committed", "result" to JsonPrimitive("stored")))

                val repeat = wire.control()
                assertEquals("probe", repeat.name)
                assertEquals("photo-2.jpg", BackupPhoto.decode(repeat).displayName)
                wire.send(repeat.reply("presence", "result" to JsonPrimitive("alreadyPresent")))
                val next = wire.control()
                assertEquals("probe", next.name)
                assertEquals("photo-4.jpg", BackupPhoto.decode(next).displayName)
                assertEquals(largePhotoSize, BackupPhoto.decode(next).byteCount)
                largeProbeReceived.countDown()
                wire.send(next.reply("presence", "result" to JsonPrimitive("alreadyPresent")))
                val finish = wire.control()
                assertEquals("finishBatch", finish.name)
                assertEquals(2, finish.integer("failed"))
                wire.send(finish.reply("batchFinished"))
            }) { endpoint ->
                withSender(fingerprint, endpoint) { session ->
                    val updates = mutableListOf<BatchProgress>()
                    val result = session.send(6, { index, _ ->
                        if (index == 4) assertTrue(firstBodyReceived.await(5, TimeUnit.SECONDS))
                        if (index == 5) {
                            assertTrue(largeProbeReceived.await(5, TimeUnit.SECONDS))
                            throw PhotoException(PhotoFailure.SOURCE)
                        }
                        val digest = listOf('a', 'b', 'a', 'c', 'd')[index].toString().repeat(64)
                        val file = files.resolve("$index.part").apply { writeBytes(byteArrayOf(if (index == 2) 0 else index.toByte())) }
                        if (index == 4) RandomAccessFile(file, "rw").use { it.setLength(largePhotoSize) }
                        PreparedPhoto(BackupPhoto(digest, file.length(), "photo-$index.jpg"), file).also {
                            if (index == 4) nextGroupReady.countDown()
                        }
                    }, updates::add)
                    assertEquals(
                        BatchProgress(6, stored = 1, skipped = 3, failed = 2, failures = setOf(PhotoFailure.CORRUPT, PhotoFailure.SOURCE)),
                        assertIs<SendResult.Completed>(result).progress,
                    )
                    val finalizing = updates.indexOfFirst { it.stage == PhotoStage.FINALIZING }
                    assertTrue(finalizing >= 0)
                    assertEquals(1, updates[finalizing + 1].stored)
                    assertEquals(emptyList(), files.list()?.toList())
                }
            }
        } finally {
            files.deleteRecursively()
        }
    }

    @Test
    fun cancellingWithPreparationInFlightReleasesEverySnapshot() = withTestIdentity { context, fingerprint ->
        val files = Files.createTempDirectory("memolight-cancel-probes").toFile()
        val uploading = CompletableDeferred<Unit>()
        val preparing = CompletableDeferred<Unit>()
        try {
            withPeer(context, { wire ->
                acceptBatch(wire, 6)
                val probes = List(4) { wire.control() }
                assertEquals(List(4) { "probe" }, probes.map { it.name })
                probes.forEach { wire.send(it.reply("presence", "result" to JsonPrimitive("missing"))) }
                val commit = wire.control()
                assertEquals("commit", commit.name)
                assertIs<Frame.Bytes>(wire.read())
                wire.control().check("endBody", commit.string("id"))
                uploading.complete(Unit)
                assertFailsWith<IOException> { wire.control() }
            }) { endpoint ->
                withSender(fingerprint, endpoint) { session ->
                    val sending = async {
                        session.send(6, { index, checkActive ->
                            if (index == 5) {
                                preparing.complete(Unit)
                                while (true) {
                                    checkActive()
                                    Thread.sleep(5)
                                }
                            }
                            val file = files.resolve("$index.part").apply { writeBytes(byteArrayOf(index.toByte())) }
                            PreparedPhoto(BackupPhoto(('a' + index).toString().repeat(64), 1, "photo-$index.jpg"), file)
                        }) {}
                    }
                    uploading.await()
                    preparing.await()
                    sending.cancelAndJoin()
                    assertEquals(emptyList(), files.list()?.toList())
                }
            }
        } finally {
            files.deleteRecursively()
        }
    }

    @Test
    fun aReplyToTheWrongPipelinedProbeClosesTheConnection() = withTestIdentity { context, fingerprint ->
        val files = Files.createTempDirectory("memolight-probe-id").toFile()
        try {
            withPeer(context, { wire ->
                acceptBatch(wire, 2)
                val probes = List(2) { wire.control() }
                assertEquals(List(2) { "probe" }, probes.map { it.name })
                wire.send(probes[1].reply("presence", "result" to JsonPrimitive("missing")))
                assertFailsWith<IOException> { wire.control() }
            }) { endpoint ->
                withSender(fingerprint, endpoint) { session ->
                    assertFailsWith<IOException> {
                        session.send(2, { index, _ ->
                            val file = files.resolve("$index.part").apply { writeBytes(byteArrayOf(index.toByte())) }
                            PreparedPhoto(BackupPhoto(('a' + index).toString().repeat(64), 1, "photo-$index.jpg"), file)
                        }) {}
                    }
                    assertEquals(emptyList(), files.list()?.toList())
                }
            }
        } finally {
            files.deleteRecursively()
        }
    }

    @Test
    fun interruptedProbeDrainKeepsConfirmedHitsAndErrors() = assertConfirmedUntilDisconnect(duringCommit = false)

    @Test
    fun interruptedCommitKeepsConfirmedHitsAndErrorsFromLaterPhotos() = assertConfirmedUntilDisconnect(duringCommit = true)

    private fun assertConfirmedUntilDisconnect(duringCommit: Boolean) = withTestIdentity { context, fingerprint ->
        val files = Files.createTempDirectory("memolight-retain-replies").toFile()
        try {
            withPeer(context, { wire ->
                acceptBatch(wire, 4)
                val probes = List(4) { wire.control() }
                assertEquals(List(4) { "probe" }, probes.map { it.name })
                wire.send(probes[0].reply("presence", "result" to JsonPrimitive("missing")))
                wire.send(probes[1].reply("presence", "result" to JsonPrimitive("alreadyPresent")))
                wire.send(probes[2].reply("itemError", "failure" to JsonObject(mapOf("code" to JsonPrimitive("corruptBackup")))))
                if (duringCommit) {
                    wire.send(probes[3].reply("presence", "result" to JsonPrimitive("missing")))
                    val commit = wire.control()
                    assertEquals("commit", commit.name)
                    assertEquals("photo-0.jpg", BackupPhoto.decode(commit).displayName)
                    assertIs<Frame.Bytes>(wire.read())
                    wire.control().check("endBody", commit.string("id"))
                }
            }) { endpoint ->
                withSender(fingerprint, endpoint) { session ->
                    val updates = mutableListOf<BatchProgress>()
                    assertFailsWith<IOException> {
                        session.send(4, { index, _ ->
                            val file = files.resolve("$index.part").apply { writeBytes(byteArrayOf(index.toByte())) }
                            PreparedPhoto(BackupPhoto(('a' + index).toString().repeat(64), 1, "photo-$index.jpg"), file)
                        }, updates::add)
                    }
                    assertEquals(
                        BatchProgress(4, skipped = 1, failed = 1, failures = setOf(PhotoFailure.CORRUPT)),
                        updates.last(),
                    )
                    assertEquals(emptyList(), files.list()?.toList())
                }
            }
        } finally {
            files.deleteRecursively()
        }
    }

    private fun acceptBatch(wire: Wire, count: Int) {
        assertEquals("hello", wire.control().name)
        wire.send(Control.decode("""{"accepted":{"version":3}}"""))
        assertEquals("ready", wire.control().name)
        wire.send(Control.decode("""{"ready":{"requiresBatch":true}}"""))
        val offer = wire.control()
        assertEquals("offerBatch", offer.name)
        assertEquals(count, offer.integer("total"))
        wire.send(offer.reply("batchDecision", "accepted" to JsonPrimitive(true)))
    }

    private fun Control.reply(name: String, vararg fields: Pair<String, JsonElement>) =
        Control.of(name, "id" to JsonPrimitive(string("id")), *fields)

    private fun withSender(fingerprint: ByteArray, endpoint: InetSocketAddress, use: suspend CoroutineScope.(BackupSession) -> Unit) =
        runBlocking {
            LanConnection().use { connection ->
                connection.join(invitation(fingerprint), endpoint)
                connection.approve()
                val unused = object : BackupLibrary {
                    override fun contains(photo: BackupPhoto): Boolean = error("Unexpected lookup")
                    override fun store(photo: BackupPhoto, body: (OutputStream) -> Unit): Boolean = error("Unexpected commit")
                }
                BackupSession(connection, this, unused, { error("Unexpected incoming batch") }, { _, _ -> }, {}).use { session ->
                    session.start()
                    withTimeout(10_000) { use(session) }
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

}

internal fun withTestIdentity(test: (SSLContext, ByteArray) -> Unit) {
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
