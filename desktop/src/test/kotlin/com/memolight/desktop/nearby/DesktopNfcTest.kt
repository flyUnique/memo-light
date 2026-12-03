package com.memolight.desktop.nearby

import javax.smartcardio.CommandAPDU
import javax.smartcardio.ResponseAPDU
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith

class DesktopNfcTest {
    @Test
    fun writesOnlyTheFixedInteroperableMarkerAndPublishesLengthLast() {
        val tag = Tag()
        val target = Type4NfcTag(tag::transmit)
        assertEquals(NfcResult.EMPTY, target.access(write = false))
        assertEquals(NfcResult.WRITTEN, target.access(write = true))
        assertEquals(NfcResult.MARKER, target.access(write = false))
        assertEquals(listOf(0, 2, 10, 18, 26, 0), tag.offsets)
        assertContentEquals("memolight-nearby:1".encodeToByteArray(), tag.content.copyOfRange(9, 27))
    }

    @Test
    fun preservesAFormattedOccupiedTagAndAnAlreadyMarkedTag() {
        val tag = Tag().apply { content[1] = 4; content[2] = 1 }
        val target = Type4NfcTag(tag::transmit)
        assertEquals(NfcResult.OCCUPIED, target.access(write = true))
        assertEquals(emptyList(), tag.offsets)

        val marked = Tag().apply {
            val marker = Type4NfcTag.nearbyMarker()
            content[1] = marker.size.toByte()
            marker.copyInto(content, 2)
        }
        assertEquals(NfcResult.MARKER, Type4NfcTag(marked::transmit).access(write = true))
        assertEquals(emptyList(), marked.offsets)
    }

    @Test
    fun refusesReadOnlyTagsAndKeepsInterruptedMessagesUnpublished() {
        val readOnly = Tag().apply { cc[14] = -1 }
        assertEquals(NfcResult.READ_ONLY, Type4NfcTag(readOnly::transmit).access(write = true))
        assertEquals(emptyList(), readOnly.offsets)

        val interrupted = Tag(failAt = 10)
        val tag = Type4NfcTag(interrupted::transmit)
        assertFailsWith<java.io.IOException> { tag.access(write = true) }
        assertEquals(0, interrupted.content[1].toInt())
        assertEquals(NfcResult.EMPTY, tag.access(write = false))
    }

    private class Tag(private val failAt: Int = -1) {
        val cc = byteArrayOf(0, 15, 0x20, 0, 16, 0, 8, 4, 6, 0xe1.toByte(), 4, 0, 64, 0, 0)
        val content = ByteArray(64)
        val offsets = mutableListOf<Int>()
        private var file = 0

        fun transmit(command: CommandAPDU): ResponseAPDU {
            val offset = command.p1 * 256 + command.p2
            val data = when (command.ins) {
                0xa4 -> {
                    if (command.p1 == 0) file = command.data.last().toInt()
                    byteArrayOf()
                }
                0xb0 -> (if (file == 3) cc else content).copyOfRange(offset, offset + command.ne)
                0xd6 -> {
                    if (offset == failAt) return ResponseAPDU(byteArrayOf(0x65, 0x81.toByte()))
                    offsets += offset
                    command.data.copyInto(content, offset)
                    byteArrayOf()
                }
                else -> error("Unexpected command")
            }
            return ResponseAPDU(data + byteArrayOf(0x90.toByte(), 0))
        }
    }
}
