package com.memolight.desktop.pairing

import com.memolight.desktop.DesktopWorkspace
import com.memolight.desktop.PairingPhase
import com.memolight.desktop.storage.DesktopLibrary
import com.memolight.desktop.storage.SecretProtection
import com.memolight.protocol.BackupSession
import com.memolight.protocol.BatchProgress
import com.memolight.protocol.PHOTO_CHUNK_SIZE
import com.memolight.protocol.PhotoFailure
import com.memolight.protocol.ReceiveDecision
import com.memolight.protocol.SendResult
import java.awt.image.BufferedImage
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import java.net.Inet4Address
import java.net.InetAddress
import java.net.Socket
import java.net.URI
import java.nio.ByteBuffer
import java.nio.file.Files
import java.nio.file.Path
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.util.Base64
import java.util.HexFormat
import java.util.UUID
import java.util.concurrent.TimeUnit
import javax.imageio.ImageIO
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket
import javax.net.ssl.X509TrustManager
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withContext
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class WebTransferTest {
    @get:Rule val temporary = TemporaryFolder()
    private val endpoint = WebAddress(InetAddress.getByName("127.0.0.1") as Inet4Address, 8)
    private val pairing get() = DesktopPairing(temporary.root.toPath(), FixtureProtection, webAddress = { endpoint })

    @Test
    fun permitsOnlyPrivateAddressesOnTheSameSubnet() {
        val address = WebAddress(InetAddress.getByName("192.168.21.139") as Inet4Address, 25)
        assertTrue(address.contains(InetAddress.getByName("192.168.21.147")))
        for (peer in listOf("192.168.21.1", "192.168.22.147", "100.64.2.1", "8.8.8.8", "::1")) {
            assertFalse(address.contains(InetAddress.getByName(peer)))
        }
    }

    @Test
    fun websocketUnmasksFragmentsAndAnswersControlFramesWhileReading() {
        val frame = v3(2, ByteArray(PHOTO_CHUNK_SIZE) { it.toByte() })
        val fragments = masked(frame.copyOfRange(0, 800), 2) + masked(byteArrayOf(5), 137) +
            masked(frame.copyOfRange(800, frame.size), 128)
        val output = ByteArrayOutputStream()
        val input = WebSocketInput(fragments.inputStream(), WebSocketOutput(output)) {}
        assertContentEquals(frame, input.readNBytes(frame.size))
        assertContentEquals(byteArrayOf(138.toByte(), 1, 5), output.toByteArray())
    }

    @Test
    fun websocketWritesCompleteAndPartialFramesWithoutSharingBuffersWithControlReplies() {
        val output = ByteArrayOutputStream()
        val writer = WebSocketOutput(output)
        val frame = v3(2, byteArrayOf(42))
        val expected = byteArrayOf(130.toByte(), frame.size.toByte()) + frame
        val packet = byteArrayOf(0) + frame + byteArrayOf(1)
        writer.write(packet, 1, frame.size)
        packet.fill(0)
        writer.flush()
        writer.write(frame.first().toInt())
        writer.control(10, byteArrayOf(12), 1)
        writer.write(frame, 1, frame.size - 1)
        writer.flush()
        assertContentEquals(expected + byteArrayOf(138.toByte(), 1, 12) + expected, output.toByteArray())
        assertFailsWith<IOException> { writer.write(ByteArray(PHOTO_CHUNK_SIZE + 6)) }
    }

    @Test
    fun websocketRejectsUnmaskedOversizeMalformedAndCrossMessageFrames() {
        val malformed = listOf(
            byteArrayOf(130.toByte(), 1, 0),
            masked(v3(2, byteArrayOf(1)), 129),
            masked(v3(2, ByteArray(PHOTO_CHUNK_SIZE + 1))),
            masked(v3(2, byteArrayOf(1)) + byteArrayOf(3)),
            masked(v3(2, byteArrayOf(1)), 128),
            masked(byteArrayOf(3), 9),
        )
        for (bytes in malformed) {
            val input = WebSocketInput(bytes.inputStream(), WebSocketOutput(ByteArrayOutputStream())) {}
            assertFailsWith<IOException> { input.read() }
        }
    }

    @Test
    fun cancellableHttpsInvitationHasNoSecretsInItsPageAndChecksHostAndOrigin() = runBlocking {
        withTimeout(15_000) {
            val invitation = CompletableDeferred<URI>()
            val server = async { pairing.hostWeb { link, _, _ -> invitation.complete(URI(link)) } }
            val uri = invitation.await()
            val page = uri.request("GET / HTTP/1.1\r\nHost: ${uri.authority}\r\n\r\n")
            assertTrue(page.startsWith("HTTP/1.1 200"))
            val headers = page.substringBefore("\r\n\r\n")
            assertTrue("Cache-Control: no-store" in headers)
            val policy = headers.lineSequence().single { it.startsWith("Content-Security-Policy: ") }
            assertTrue("default-src 'none';" in policy)
            assertTrue("; img-src blob:;" in policy)
            val script = page.substringAfter("<script>").substringBefore("</script>").replace("\r\n", "\n")
            val hash = MessageDigest.getInstance("SHA-256").digest(script.encodeToByteArray())
            assertTrue("script-src 'sha256-${Base64.getEncoder().encodeToString(hash)}';" in policy)
            assertTrue("connect-src 'self' wss://${uri.authority};" in policy)
            assertTrue("光影拾记" in page)
            assertFalse(uri.fragment.split('.')[1] in page)
            for (invalid in listOf(
                "GET / HTTP/1.1\r\nHost: elsewhere\r\n\r\n",
                "GET / HTTP/1.1\r\nHost: ${uri.authority}\r\nHost: elsewhere\r\n\r\n",
                "GET /photos HTTP/1.1\r\nHost: ${uri.authority}\r\n\r\n",
                uri.upgrade().replace("Origin: https://${uri.authority}", "Origin: https://elsewhere"),
            )) assertTrue(uri.request(invalid).startsWith("HTTP/1.1 4"))
            server.cancelAndJoin()
            assertFailsWith<IOException> { Socket(uri.host, uri.port).close() }
            Unit
        }
    }

    @Test
    fun browserAndWorkspaceConfirmRejectTransferBothWaysAndDeduplicateInOneSession() = runBlocking {
        withTimeout(20_000) {
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
            val data = temporary.root.toPath().resolve("desktop")
            val desktop = DesktopWorkspace(scope, data, pairing)
            try {
                val album = temporary.newFolder("photos").toPath()
                desktop.state.first { it.settingsLoaded }
                withContext(Dispatchers.Main) { desktop.saveFolder(album) }
                desktop.state.first { !it.savingFolder }
                withContext(Dispatchers.Main) { desktop.startWebTransfer() }
                val waiting = checkNotNull(desktop.state.first { it.pairing?.phase == PairingPhase.WAITING }.pairing)
                val uri = URI(checkNotNull(waiting.code))
                assertEquals(uri.fragment.split('.')[2], waiting.webFingerprint)
                assertEquals(uri.fragment.take(6).uppercase(), waiting.displayId)
                uri.open().use { socket ->
                    val rejected = Browser(socket, uri)
                    rejected.send("hello", """"version":3,"token":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="""")
                    rejected.take("rejectedInvitation")
                }
                uri.open().use { socket ->
                    val web = Browser(socket, uri)
                    val token = Base64.getEncoder().encodeToString(Base64.getUrlDecoder().decode(uri.fragment.split('.')[1]))
                    web.send("hello", """"version":3,"token":"$token"""")
                    web.take("accepted")
                    desktop.state.first { it.pairing?.phase == PairingPhase.CONFIRMING }
                    assertFailsWith<IOException> { Socket(uri.host, uri.port).close() }
                    withContext(Dispatchers.Main) { desktop.confirmPairing() }
                    web.take("ready")
                    assertTrue(desktop.state.value.devices.isEmpty())
                    web.send("ready", """"requiresBatch":true""")
                    val device = desktop.state.first { it.devices.isNotEmpty() }.devices.single()
                    assertTrue(device.browser)
                    assertEquals(waiting.displayId, device.displayId)

                    val original = temporary.newFile("photo.png")
                    val image = BufferedImage(224, 224, BufferedImage.TYPE_INT_RGB)
                    val random = java.util.Random(12)
                    for (y in 0 until image.height) for (x in 0 until image.width) image.setRGB(x, y, random.nextInt())
                    ImageIO.write(image, "png", original)
                    val bytes = original.readBytes()
                    assertTrue(bytes.size > PHOTO_CHUNK_SIZE)
                    val library = DesktopLibrary(album.resolve("Memolight"), data.resolve("cache"))
                    suspend fun offer(accept: Boolean) {
                        web.send("offerBatch", """"id":"${UUID.randomUUID()}","total":1""")
                        val request = checkNotNull(desktop.state.first { it.incoming != null }.incoming)
                        withContext(Dispatchers.Main) {
                            desktop.viewIncoming(request)
                            desktop.decide(request, accept)
                        }
                        assertEquals("$accept", web.take("batchDecision")["accepted"].toString())
                    }
                    offer(false)
                    assertTrue(library.list().isEmpty())
                    repeat(2) { round ->
                        offer(true)
                        val photo = """"photo":{"digest":"${digest(bytes)}","byteCount":${bytes.size},"displayName":"$round.png"}"""
                        web.send("probe", """"id":"${UUID.randomUUID()}",$photo""")
                        val expected = if (round == 0) "missing" else "alreadyPresent"
                        assertEquals(expected, web.take("presence")["result"]?.jsonPrimitive?.content)
                        if (round == 0) {
                            val id = UUID.randomUUID()
                            web.send("commit", """"id":"$id",$photo""")
                            for (start in bytes.indices step PHOTO_CHUNK_SIZE) {
                                web.bytes(bytes.copyOfRange(start, minOf(start + PHOTO_CHUNK_SIZE, bytes.size)))
                            }
                            web.send("endBody", """"id":"$id"""")
                            assertEquals("stored", web.take("committed")["result"]?.jsonPrimitive?.content)
                        }
                        web.send("finishBatch", """"id":"${UUID.randomUUID()}","failed":0""")
                        web.take("batchFinished")
                        desktop.state.first { !it.devices.single().receiving }
                    }
                    assertEquals(-1L, Files.mismatch(original.toPath(), library.list().single().file))
                    withContext(Dispatchers.Main) {
                        desktop.setSelection(listOf(original.toPath()))
                        desktop.send(desktop.state.value)
                    }
                    web.reply("offerBatch", "batchDecision", ""","accepted":true""")
                    web.reply("probe", "presence", ""","result":"missing"""")
                    val commit = web.take("commit").getValue("id").jsonPrimitive.content
                    val received = ByteArrayOutputStream()
                    while (received.size() < bytes.size) received.write(web.read(2))
                    assertContentEquals(bytes, received.toByteArray())
                    assertEquals(commit, web.take("endBody").getValue("id").jsonPrimitive.content)
                    web.send("committed", """"id":"$commit","result":"stored"""")
                    web.reply("finishBatch", "batchFinished", "")
                    val completed = desktop.state.first { !it.devices.single().sending }.devices.single()
                    assertEquals(1, completed.sent?.stored)
                    assertEquals("网页已接收", completed.sendOutcome)
                    withContext(Dispatchers.Main) { desktop.retry(completed) }
                    web.reply("offerBatch", "batchDecision", ""","accepted":false""")
                    val declined = desktop.state.first { !it.devices.single().sending }.devices.single()
                    assertEquals("对方已拒绝本批", declined.sendOutcome)
                    assertTrue(desktop.state.value.canRetry(declined))
                    withContext(Dispatchers.Main) { desktop.retry(declined) }
                    web.reply("offerBatch", "batchDecision", ""","accepted":true""")
                    web.reply("probe", "itemError", ""","failure":{"code":"storage"}""")
                    web.reply("finishBatch", "batchFinished", "")
                    val full = desktop.state.first { !it.devices.single().sending }.devices.single()
                    assertEquals(setOf(PhotoFailure.STORAGE), full.sent?.failures)
                    assertEquals("网页收到 0 张，1 张失败", full.sendOutcome)
                    assertTrue(desktop.state.value.canRetry(full))
                    assertFalse(full.repeat)
                    withContext(Dispatchers.Main) { desktop.retry(full) }
                    web.reply("offerBatch", "batchDecision", ""","accepted":true""")
                    web.reply("probe", "presence", ""","result":"alreadyPresent"""")
                    web.reply("finishBatch", "batchFinished", "")
                    val duplicate = desktop.state.first { !it.devices.single().sending }.devices.single()
                    assertEquals(1, duplicate.sent?.skipped)
                    assertEquals("网页已接收", duplicate.sendOutcome)
                    assertTrue(duplicate.repeat)
                }
            } finally {
                withContext(Dispatchers.Main) { desktop.shutdown() }
                scope.cancel()
            }
        }
    }

    @Test
    fun chromeChecksActualDownloadsAndSendsTheSameFileTwice() = runBlocking {
        assumeTrue(System.getenv("MEMOLIGHT_TEST_WEB") == "1")
        withTimeout(45_000) {
            val root = Path.of("..").toAbsolutePath().normalize()
            val base = temporary.root.toPath()
            val library = DesktopLibrary(base.resolve("Memolight"), base.resolve("cache")).apply { initialize() }
            val invitation = CompletableDeferred<URI>()
            val server = async { pairing.hostWeb { link, _, _ -> invitation.complete(URI(link)) } }
            val uri = invitation.await()
            val certificate = uri.open().use { Base64.getEncoder().encodeToString(it.session.peerCertificates.first().encoded) }
            val browser = ProcessBuilder("node", "scripts/test-web-transfer.mjs").directory(root.toFile())
                .redirectError(ProcessBuilder.Redirect.INHERIT).start()
            try {
                browser.outputStream.bufferedWriter().use {
                    it.write("""{"url":"$uri","certificate":"$certificate"}""")
                }
                val driver = async(Dispatchers.IO) {
                    assertTrue(browser.waitFor(35, TimeUnit.SECONDS), "Chrome driver timed out")
                    assertEquals(0, browser.exitValue())
                    assertTrue(browser.inputStream.bufferedReader().readText().contains("Browser transfer passed"))
                }
                server.await().use { connection ->
                    pairing.approve(connection)
                    val receipts = Channel<BatchProgress>(Channel.UNLIMITED)
                    BackupSession(connection, this, library, { ReceiveDecision.ACCEPT }, { progress, finished ->
                        if (finished) receipts.trySend(progress)
                    }, {}).use { session ->
                        session.start()
                        val lighthouse = root.resolve("Prototype/assets/lighthouse.jpg")
                        assertEquals(SendResult.Declined, session.send(2, { _, _ -> error("Declined") }) {})
                        val sent = session.send(1, { _, check -> library.prepare(lighthouse, check) }) {}
                        assertEquals(1, assertIs<SendResult.Completed>(sent).progress.stored)
                        assertEquals(1, receipts.receive().stored)
                        assertEquals(1, receipts.receive().skipped)
                        assertEquals(-1L, Files.mismatch(root.resolve("Prototype/assets/lake.jpg"), library.list().single().file))
                        driver.await()
                    }
                }
            } finally {
                if (browser.isAlive) browser.destroy()
            }
        }
    }

    private inner class Browser(socket: SSLSocket, uri: URI) {
        private val input = DataInputStream(socket.inputStream)
        private val out = socket.outputStream

        init {
            out.write(uri.upgrade().encodeToByteArray())
            val headers = StringBuilder()
            while (!headers.endsWith("\r\n\r\n")) headers.append(input.readUnsignedByte().toChar())
            assertTrue(headers.startsWith("HTTP/1.1 101"))
            assertTrue("Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=" in headers)
        }

        fun send(name: String, fields: String) =
            out.write(masked(v3(1, """{"$name":{$fields}}""".encodeToByteArray())))

        fun bytes(chunk: ByteArray) = out.write(masked(v3(2, chunk)))

        fun take(name: String) = Json.parseToJsonElement(read(1).decodeToString()).jsonObject.getValue(name).jsonObject

        fun reply(request: String, response: String, fields: String) {
            val id = take(request).getValue("id").jsonPrimitive.content
            send(response, """"id":"$id"$fields""")
        }

        fun read(kind: Int): ByteArray {
            assertEquals(130, input.readUnsignedByte())
            val length = when (val code = input.readUnsignedByte()) {
                126 -> input.readUnsignedShort()
                127 -> input.readLong().toInt()
                else -> code
            }
            assertTrue(length in 6..(PHOTO_CHUNK_SIZE + 5))
            assertEquals(kind, input.readUnsignedByte())
            assertEquals(length - 5, input.readInt())
            return input.readNBytes(length - 5)
        }
    }

    private fun URI.request(get: String): String = open().use {
        it.outputStream.write(get.encodeToByteArray())
        it.inputStream.readBytes().decodeToString()
    }

    private fun URI.open(): SSLSocket {
        val pin = fragment.split('.').last()
        val trust = object : X509TrustManager {
            override fun checkServerTrusted(chain: Array<out X509Certificate>, authType: String?) {
                if (digest(chain.first().encoded) != pin) throw CertificateException()
            }
            override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) = throw CertificateException()
            override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
        }
        val context = SSLContext.getInstance("TLSv1.3").apply { init(null, arrayOf(trust), null) }
        return (context.socketFactory.createSocket(host, port) as SSLSocket).apply {
            soTimeout = 4_000
            startHandshake()
            assertEquals("TLSv1.3", session.protocol)
        }
    }

    private fun URI.upgrade() = "GET /session HTTP/1.1\r\nHost: $authority\r\nOrigin: https://$authority\r\n" +
        "Connection: keep-alive, Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" +
        "Sec-WebSocket-Version: 13\r\n\r\n"

    private fun digest(bytes: ByteArray): String = HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(bytes))

    private fun v3(kind: Int, body: ByteArray) = ByteBuffer.allocate(5 + body.size)
        .put(kind.toByte()).putInt(body.size).put(body).array()

    private fun masked(bytes: ByteArray, first: Int = 130): ByteArray {
        val out = ByteArrayOutputStream()
        DataOutputStream(out).use { stream ->
            stream.writeByte(first)
            when {
                bytes.size < 126 -> stream.writeByte(128 + bytes.size)
                bytes.size < 65536 -> {
                    stream.writeByte(254)
                    stream.writeShort(bytes.size)
                }
                else -> {
                    stream.writeByte(255)
                    stream.writeLong(bytes.size.toLong())
                }
            }
            stream.writeInt(0x03040506)
            bytes.forEachIndexed { index, byte -> stream.writeByte(byte.toInt() xor (3 + index % 4)) }
        }
        return out.toByteArray()
    }

    private object FixtureProtection : SecretProtection {
        override fun protect(bytes: ByteArray, context: ByteArray) = bytes.reversedArray()
        override fun unprotect(bytes: ByteArray, context: ByteArray) = bytes.reversedArray()
    }
}
