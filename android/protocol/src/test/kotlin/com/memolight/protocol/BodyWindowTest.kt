package com.memolight.protocol

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.OutputStream
import java.nio.file.Files
import java.util.UUID
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.JsonPrimitive

class BodyWindowTest {
    private val payload = ByteArray(393_223) { (it % 251).toByte() }

    private fun prepared(length: Int = payload.size): PreparedPhoto {
        val file = Files.createTempFile("memolight-body", ".part").toFile()
        file.writeBytes(payload.copyOf(length))
        return PreparedPhoto(BackupPhoto("a".repeat(64), payload.size.toLong(), "photo.png"), file)
    }

    private fun Wire.approve(bodyWindow: String) {
        assertEquals("hello", control().name)
        send(Control.decode("""{"accepted":{"version":3}}"""))
        val ready = control()
        assertEquals(196_608, ready.integer("bodyWindow"))
        assertEquals(JsonPrimitive(true), ready.fields["bodyStream"])
        send(Control.decode("""{"ready":{"requiresBatch":true,"bodyWindow":$bodyWindow}}"""))
    }

    private fun Wire.acceptUpload(): Control {
        send(control().reply("batchDecision", "accepted" to JsonPrimitive(true)))
        send(control().reply("presence", "result" to JsonPrimitive("missing")))
        return control().also { assertEquals("commit", it.name) }
    }

    private fun Wire.readSegment(start: Int, end: Int) {
        var pos = start
        while (pos < end) {
            val frame = assertIs<Frame.Bytes>(read())
            pos += frame.length
            assertTrue(pos <= end)
            assertContentEquals(payload.copyOfRange(pos - frame.length, pos), frame.data.copyOf(frame.length))
        }
    }

    @Test
    fun exactWindowNegotiationKeepsShortSourcesAndSubsequentRetriesAligned() = withTestIdentity { context, pin ->
        for (field in listOf("196608", """196608,"bodyStream":true""", "196607", "\"196608\"", "null")) {
            withPeer(context, { wire ->
                wire.approve(field)
                for (short in listOf(true, false)) {
                    val commit = wire.acceptUpload()
                    wire.readSegment(0, 196_608)
                    if (field == "196608") wire.send(commit.reply("bodyReceived", "offset" to JsonPrimitive(196_608)))
                    if (short) {
                        wire.readSegment(196_608, 196_611)
                        wire.control().check("abortBody", commit.string("id"))
                        wire.send(Control.decode("""{"itemError":{"id":"${commit.string("id")}","failure":{"code":"sourceUnavailable"}}}"""))
                    } else {
                        wire.readSegment(196_608, 393_216)
                        if (field == "196608") wire.send(commit.reply("bodyReceived", "offset" to JsonPrimitive(393_216)))
                        wire.readSegment(393_216, payload.size)
                        wire.control().check("endBody", commit.string("id"))
                        wire.send(commit.reply("committed", "result" to JsonPrimitive("stored")))
                    }
                    val finish = wire.control()
                    assertEquals(if (short) 1 else 0, finish.integer("failed"))
                    wire.send(finish.reply("batchFinished"))
                }
            }) { endpoint ->
                withSender(pin, endpoint) { session ->
                    val short = session.send(1, { _, _ -> prepared(196_611) }) {}
                    assertEquals(setOf(PhotoFailure.SOURCE), assertIs<SendResult.Completed>(short).progress.failures)
                    val retry = session.send(1, { _, _ -> prepared() }) {}
                    assertEquals(BatchProgress(1, stored = 1), assertIs<SendResult.Completed>(retry).progress)
                }
            }
        }
    }

    @Test
    fun badBodyReceiptsStopAtTheBoundaryAndNeverCountAsCommits() = withTestIdentity { context, pin ->
        for (kind in listOf("wrongId", "wrongOffset", "stringOffset", "earlyCommit", "lostCommit")) {
            withPeer(context, { wire ->
                wire.approve("196608")
                val commit = wire.acceptUpload()
                wire.readSegment(0, 196_608)
                when (kind) {
                    "wrongId" -> wire.send(Control.decode("""{"bodyReceived":{"id":"${UUID.randomUUID()}","offset":196608}}"""))
                    "wrongOffset" -> wire.send(commit.reply("bodyReceived", "offset" to JsonPrimitive(196_609)))
                    "stringOffset" -> wire.send(commit.reply("bodyReceived", "offset" to JsonPrimitive("196608")))
                    "earlyCommit" -> wire.send(commit.reply("committed", "result" to JsonPrimitive("stored")))
                    else -> {
                        wire.send(commit.reply("bodyReceived", "offset" to JsonPrimitive(196_608)))
                        wire.readSegment(196_608, 393_216)
                        wire.send(commit.reply("bodyReceived", "offset" to JsonPrimitive(393_216)))
                        wire.readSegment(393_216, payload.size)
                        wire.control().check("endBody", commit.string("id"))
                        return@withPeer
                    }
                }
                assertFailsWith<IOException> { wire.read() }
            }) { endpoint ->
                withSender(pin, endpoint) { session ->
                    val updates = mutableListOf<BatchProgress>()
                    assertFailsWith<IOException> { session.send(1, { _, _ -> prepared() }, updates::add) }
                    assertEquals(0, updates.last().completed)
                }
            }
        }
    }

    @Test
    fun crossingAWindowFailsBeforeWritingTheOffendingFrameOnlyWhenNegotiated() = withTestIdentity { context, pin ->
        for (negotiated in listOf(true, false)) {
            val output = ByteArrayOutputStream()
            withPeer(context, { wire ->
                wire.approve(if (negotiated) "196608" else "null")
                val id = UUID.randomUUID().toString()
                wire.send(Control.decode("""{"offerBatch":{"id":"$id","total":1}}"""))
                assertTrue(wire.control().boolean("accepted"))
                val photo = BackupPhoto("a".repeat(64), 196_609L, "photo.png")
                wire.send(Control.of("commit", "id" to JsonPrimitive(id), "photo" to photo.json()))
                for (size in listOf(65_536, 65_536, 65_535, 2)) wire.send(payload, size)
                if (negotiated) {
                    assertFailsWith<IOException> { wire.read() }
                } else {
                    wire.send(Control.decode("""{"endBody":{"id":"$id"}}"""))
                    wire.control().check("committed", id)
                }
            }) { endpoint ->
                val memory = object : BackupLibrary {
                    override fun contains(photo: BackupPhoto) = false
                    override fun store(photo: BackupPhoto, body: (OutputStream) -> Unit): Boolean {
                        body(output)
                        return true
                    }
                }
                runBlocking {
                    LanConnection().use { client ->
                        client.join(invitation(pin), endpoint)
                        client.approve()
                        val closed = CompletableDeferred<Unit>()
                        BackupSession(client, this, memory, { ReceiveDecision.ACCEPT },
                            { _, _ -> }, { closed.complete(Unit) }).use {
                            it.start()
                            withTimeout(7_000) { closed.await() }
                            assertEquals(if (negotiated) 196_607 else 196_609, output.size())
                        }
                    }
                }
            }
        }
    }

    @Test
    fun storageFailureAtTheBoundaryStillDrainsAndAcknowledgesEachWindow() = withTestIdentity { context, pin ->
        withPeer(context, { wire ->
            wire.approve("196608")
            for (failed in listOf(1, 0)) {
                val id = UUID.randomUUID().toString()
                wire.send(Control.decode("""{"offerBatch":{"id":"$id","total":1}}"""))
                assertTrue(wire.control().boolean("accepted"))
                val photo = BackupPhoto("a".repeat(64), 589_824L, "photo.png")
                wire.send(Control.of("commit", "id" to JsonPrimitive(id), "photo" to photo.json()))
                for (window in 1..3) {
                    for (size in listOf(7, 65_529, 65_536, 65_536)) wire.send(payload, size)
                    if (window != 3) {
                        val receipt = wire.control()
                        receipt.check("bodyReceived", id)
                        assertEquals(window * 196_608, receipt.integer("offset"))
                    }
                }
                wire.send(Control.decode("""{"endBody":{"id":"$id"}}"""))
                val result = wire.control()
                result.check(if (failed == 1) "itemError" else "committed", id)
                if (failed == 1) assertEquals(PhotoFailure.STORAGE, PhotoFailure.fromReply(result))
                wire.send(Control.decode("""{"finishBatch":{"id":"$id","failed":$failed}}"""))
                wire.control().check("batchFinished", id)
            }
        }) { endpoint ->
            val memory = object : BackupLibrary {
                var fail = true
                override fun contains(photo: BackupPhoto) = false
                override fun store(photo: BackupPhoto, body: (OutputStream) -> Unit): Boolean {
                    body(object : ByteArrayOutputStream() {
                        override fun write(bytes: ByteArray, start: Int, size: Int) {
                            if (fail && count + size == 196_608) {
                                fail = false
                                throw IOException()
                            }
                            super.write(bytes, start, size)
                        }
                    })
                    return true
                }
            }
            runBlocking {
                LanConnection().use { client ->
                    client.join(invitation(pin), endpoint)
                    client.approve()
                    val saved = CompletableDeferred<Unit>()
                    BackupSession(client, this, memory, { ReceiveDecision.ACCEPT },
                        { progress, done -> if (done && progress.stored == 1) saved.complete(Unit) }, {}).use {
                        it.start()
                        withTimeout(7_000) { saved.await() }
                    }
                }
            }
        }
    }
}
