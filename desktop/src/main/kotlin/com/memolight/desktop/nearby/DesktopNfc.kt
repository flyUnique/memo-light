package com.memolight.desktop.nearby

import java.io.IOException
import javax.smartcardio.CardException
import javax.smartcardio.CardTerminal
import javax.smartcardio.CommandAPDU
import javax.smartcardio.ResponseAPDU
import javax.smartcardio.TerminalFactory
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

internal enum class NfcResult {
    MARKER, WRITTEN, EMPTY, OCCUPIED, READ_ONLY, NO_READER, NO_TAG, UNSUPPORTED,
}

/** A foreground operation for NDEF-formatted NFC Forum Type 4 tags on PC/SC contactless readers. */
internal class DesktopNfc {
    fun hasReader(): Boolean = readers().isNotEmpty()

    suspend fun read(): NfcResult = access(write = false)

    suspend fun write(): NfcResult = access(write = true)

    private suspend fun access(write: Boolean): NfcResult = withContext(Dispatchers.IO) {
        val terminals = readers()
        if (terminals.isEmpty()) return@withContext NfcResult.NO_READER
        repeat(80) {
            val present = terminals.filter { runCatching(it::isCardPresent).getOrDefault(false) }
            if (present.size > 1) return@withContext NfcResult.UNSUPPORTED
            present.singleOrNull()?.let { return@withContext access(it, write) }
            delay(250)
        }
        NfcResult.NO_TAG
    }

    private fun access(terminal: CardTerminal, write: Boolean): NfcResult = try {
        val card = terminal.connect("*")
        try {
            card.beginExclusive()
            try {
                Type4NfcTag(card.basicChannel::transmit).access(write)
            } finally {
                card.endExclusive()
            }
        } finally {
            card.disconnect(false)
        }
    } catch (_: IOException) {
        NfcResult.UNSUPPORTED
    } catch (_: CardException) {
        NfcResult.UNSUPPORTED
    }

    private fun readers(): List<CardTerminal> = try {
        TerminalFactory.getDefault().terminals().list()
    } catch (_: CardException) {
        emptyList()
    } catch (_: SecurityException) {
        emptyList()
    }
}

/** Parses the capability container before issuing any write to the NFC Forum application. */
internal class Type4NfcTag(private val exchange: (CommandAPDU) -> ResponseAPDU) {
    private fun send(command: CommandAPDU): ByteArray {
        val response = exchange(command)
        if (response.sw != 0x9000) unsupported()
        return response.data
    }

    fun access(write: Boolean): NfcResult {
        send(CommandAPDU(0, 0xa4, 4, 0, NDEF_APPLICATION, 256))
        selectFile(0xe103)
        val header = read(0, 7)
        val containerLength = header.word(0)
        val maxRead = header.word(3).coerceAtMost(256)
        val maxWrite = header.word(5).coerceAtMost(255)
        if (containerLength !in 15..255 || header[2].toInt() ushr 4 != 2 || maxRead < 7) unsupported()
        val container = readRange(0, containerLength, maxRead)
        val file = findNdefFile(container)
        if (file.readAccess != 0) unsupported()
        selectFile(file.id)
        val length = read(0, 2).word(0)
        if (length > file.capacity - 2) unsupported()
        val content = readRange(2, length, maxRead)
        val result = when {
            content.isEmpty() || content.contentEquals(EMPTY_MESSAGE) -> NfcResult.EMPTY
            containsNearbyMarker(content) -> NfcResult.MARKER
            else -> NfcResult.OCCUPIED
        }
        if (!write || result != NfcResult.EMPTY) return result
        if (file.writeAccess != 0) return NfcResult.READ_ONLY
        val marker = nearbyMarker()
        if (file.capacity < marker.size + 2 || maxWrite < 2) unsupported()

        // Publish NLEN only after the entire record is present. An interrupted write still reads empty.
        update(0, byteArrayOf(0, 0))
        for (offset in marker.indices step maxWrite) {
            update(2 + offset, marker.copyOfRange(offset, (offset + maxWrite).coerceAtMost(marker.size)))
        }
        update(0, byteArrayOf(0, marker.size.toByte()))
        if (!readRange(2, read(0, 2).word(0), maxRead).contentEquals(marker)) unsupported()
        return NfcResult.WRITTEN
    }

    private fun selectFile(id: Int) {
        send(CommandAPDU(0, 0xa4, 0, 0x0c, byteArrayOf((id ushr 8).toByte(), id.toByte())))
    }

    private fun read(offset: Int, length: Int): ByteArray =
        send(CommandAPDU(0, 0xb0, offset ushr 8, offset and 0xff, length)).also {
            if (it.size != length) unsupported()
        }

    private fun readRange(offset: Int, length: Int, chunk: Int): ByteArray {
        if (offset + length > 0x8000) unsupported()
        val data = ByteArray(length)
        for (position in 0 until length step chunk) {
            read(offset + position, (length - position).coerceAtMost(chunk)).copyInto(data, position)
        }
        return data
    }

    private fun update(offset: Int, data: ByteArray) {
        send(CommandAPDU(0, 0xd6, offset ushr 8, offset and 0xff, data))
    }

    private data class NdefFile(
        val id: Int,
        val capacity: Int,
        val readAccess: Int,
        val writeAccess: Int,
    )

    private fun findNdefFile(container: ByteArray): NdefFile {
        var offset = 7
        var file: NdefFile? = null
        while (offset < container.size) {
            val type = container[offset++].unsigned()
            if (type == 0) continue
            if (type == 0xfe) break
            if (offset >= container.size) unsupported()
            val length = container[offset++].unsigned()
            if (length == 255 || length > container.size - offset) unsupported()
            if (type == 4) {
                if (length != 6 || file != null) unsupported()
                val id = container.word(offset)
                val capacity = container.word(offset + 2)
                if (id in setOf(0, 0xe102, 0xe103, 0x3f00, 0x3fff, 0xffff) || capacity !in 2..0x8000) {
                    unsupported()
                }
                file = NdefFile(id, capacity, container[offset + 4].unsigned(), container[offset + 5].unsigned())
            }
            offset += length
        }
        return file ?: unsupported()
    }

    companion object {
        private val NDEF_APPLICATION = byteArrayOf(0xd2.toByte(), 0x76, 0, 0, 0x85.toByte(), 1, 1)
        private val EMPTY_MESSAGE = byteArrayOf(0xd0.toByte(), 0, 0)
        private val MARKER = "memolight-nearby:1".encodeToByteArray()
        private const val WELL_KNOWN_TEXT = 0x54

        fun nearbyMarker(): ByteArray =
            byteArrayOf(0xd1.toByte(), 1, (3 + MARKER.size).toByte(), WELL_KNOWN_TEXT.toByte(), 2, 0x65, 0x6e) + MARKER

        fun containsNearbyMarker(message: ByteArray): Boolean {
            var cursor = 0
            var found = false
            do {
                if (message.size - cursor < 3) return false
                val header = message[cursor++].unsigned()
                if ((header and 0x80 != 0) != (cursor == 1) || header and 0x20 != 0) return false
                val typeLength = message[cursor++].unsigned()
                val payloadLengthBytes = if (header and 0x10 != 0) 1 else 4
                if (message.size - cursor < payloadLengthBytes) return false
                var payloadLength = 0L
                repeat(payloadLengthBytes) {
                    payloadLength = (payloadLength shl 8) or message[cursor++].unsigned().toLong()
                }
                val idLength = if (header and 0x08 != 0) {
                    if (cursor == message.size) return false
                    message[cursor++].unsigned()
                } else 0
                val payloadStart = cursor + typeLength + idLength
                if (payloadStart + payloadLength > message.size) return false
                val end = payloadStart + payloadLength.toInt()
                if (header and 7 == 1 && typeLength == 1 && message[cursor].unsigned() == WELL_KNOWN_TEXT &&
                    payloadStart < end
                ) {
                    val status = message[payloadStart].unsigned()
                    val textStart = payloadStart + 1 + (status and 0x3f)
                    if (status and 0xc0 == 0 && end - textStart == MARKER.size &&
                        MARKER.indices.all { message[textStart + it] == MARKER[it] }
                    ) found = true
                }
                cursor = end
                if (header and 0x40 != 0) return cursor == message.size && found
            } while (cursor < message.size)
            return false
        }

        private fun ByteArray.word(offset: Int): Int =
            (this[offset].unsigned() shl 8) or this[offset + 1].unsigned()

        private fun Byte.unsigned(): Int = toInt() and 0xff

        private fun unsupported(): Nothing = throw IOException("Unsupported contactless tag")
    }
}
