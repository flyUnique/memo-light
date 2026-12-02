package com.memolight.protocol

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.EOFException
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs
import kotlin.test.assertSame
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

class CompatibilityTest {
    private val fixtures = Json.parseToJsonElement(
        requireNotNull(javaClass.getResourceAsStream("/v3.json")).bufferedReader().use { it.readText() },
    ).jsonObject

    @Test
    fun invitationMatchesSwiftServiceAndRejectsExpiration() {
        val code = fixtures.getValue("invitation").jsonPrimitive.content
        val invitation = LanInvitation.parse(code, Instant.EPOCH)
        assertEquals(fixtures.getValue("service").jsonPrimitive.content, invitation.serviceName)
        assertContentEquals(ByteArray(32) { 2 }, invitation.fingerprint)
        assertFailsWith<PairingException> { LanInvitation.parse(code, Instant.ofEpochSecond(4102444800)) }
        assertFailsWith<PairingException> { LanInvitation.parse(code.replace("AQEB", "!!!!"), Instant.EPOCH) }
    }

    @Test
    fun swiftControlsRoundTripWithBigEndianFrameHeader() {
        val output = ByteArrayOutputStream()
        val wire = Wire(ByteArrayInputStream(byteArrayOf()), output)
        val controls = fixtures.getValue("messages").jsonArray
        for (control in controls) wire.send(Control.decode(control.toString()))
        val firstLength = controls.first().toString().encodeToByteArray().size
        assertContentEquals(byteArrayOf(1, 0, 0, 0, firstLength.toByte()), output.toByteArray().take(5).toByteArray())
        val reader = Wire(ByteArrayInputStream(output.toByteArray()), ByteArrayOutputStream())
        for (control in controls) assertEquals(control, reader.control().json)
    }

    @Test
    fun malformedHeaderIsRejectedBeforePayloadRead() {
        for (header in listOf(byteArrayOf(1, 0, 0, 64, 1), byteArrayOf(2, 0, 1, 0, 1), byteArrayOf(5, 0, 0, 0, 1))) {
            val wire = Wire(ByteArrayInputStream(header), ByteArrayOutputStream())
            assertFailsWith<ProtocolException> { wire.read() }
        }
    }

    @Test
    fun photoFramesReuseTheReadBuffer() {
        val full = ByteArray(PHOTO_CHUNK_SIZE) { it.toByte() }
        val tail = byteArrayOf(7, 8, 9)
        val end = Control.decode("""{"endBody":{}}""")
        val output = ByteArrayOutputStream()
        Wire(ByteArrayInputStream(byteArrayOf()), output).apply {
            send(full, full.size)
            send(tail, tail.size)
            send(end)
        }
        val reader = Wire(ByteArrayInputStream(output.toByteArray()), ByteArrayOutputStream())
        val first = assertIs<Frame.Bytes>(reader.read())
        assertEquals(full.size, first.length)
        assertContentEquals(full, first.data)
        val second = assertIs<Frame.Bytes>(reader.read())
        assertSame(first.data, second.data)
        assertEquals(tail.size, second.length)
        assertContentEquals(tail, second.data.copyOf(second.length))
        assertEquals(end.json, reader.control().json)
    }

    @Test
    fun truncatedPhotoFrameFailsBeforeReturningAnyBytes() {
        val headerAndPartialData = byteArrayOf(2, 0, 0, 0, 3, 7, 8)
        val wire = Wire(ByteArrayInputStream(headerAndPartialData), ByteArrayOutputStream())
        assertFailsWith<EOFException> { wire.read() }
    }
}
