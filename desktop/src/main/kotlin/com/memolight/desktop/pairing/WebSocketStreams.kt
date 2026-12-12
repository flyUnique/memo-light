package com.memolight.desktop.pairing

import com.memolight.protocol.PHOTO_CHUNK_SIZE
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream

private const val V3_HEADER = 5
private const val MAX_MESSAGE = PHOTO_CHUNK_SIZE + V3_HEADER
private const val MAX_FRAGMENTS = 128

private fun ByteArray.isFrame(start: Int, length: Int): Boolean {
    if (length <= V3_HEADER) return false
    var body = 0
    for (i in start + 1 until start + V3_HEADER) body = (body shl 8) or (this[i].toInt() and 255)
    return body == length - V3_HEADER
}

/** Wire has a single reader. Reuse the message buffer only once the previous frame was consumed. */
internal class WebSocketInput(
    input: InputStream,
    private val output: WebSocketOutput,
    private val started: () -> Unit,
) : InputStream() {
    private val reader = DataInputStream(input)
    private val message = ByteArray(MAX_MESSAGE)
    private val control = ByteArray(125)
    private val mask = ByteArray(4)
    private var offset = 0
    private var limit = 0

    override fun read(): Int {
        if (offset == limit) nextMessage()
        return message[offset++].toInt() and 255
    }

    override fun read(bytes: ByteArray, off: Int, len: Int): Int {
        if (len == 0) return 0
        if (offset == limit) nextMessage()
        val count = minOf(len, limit - offset)
        message.copyInto(bytes, off, offset, offset + count)
        offset += count
        return count
    }

    private fun nextMessage() {
        offset = 0
        limit = 0
        var fragments = 0
        while (true) {
            val first = reader.readUnsignedByte()
            if (fragments == 0) started()
            val second = reader.readUnsignedByte()
            val final = first and 128 != 0
            val opcode = first and 15
            if (first and 112 != 0 || second and 128 == 0) invalid()
            val length = when (val n = second and 127) {
                126 -> reader.readUnsignedShort().takeIf { it >= 126 } ?: invalid()
                127 -> reader.readLong().takeIf { it in 65536L..MAX_MESSAGE.toLong() }?.toInt() ?: invalid()
                else -> n
            }
            if (opcode >= 8) {
                if (!final || length > control.size) invalid()
                unmask(control, 0, length)
                when (opcode) {
                    8 -> {
                        if (length == 1) invalid()
                        output.control(8, control, 0)
                        throw EOFException()
                    }
                    9 -> output.control(10, control, length)
                    10 -> Unit
                    else -> invalid()
                }
                continue
            }
            if (opcode != (if (fragments == 0) 2 else 0) || ++fragments > MAX_FRAGMENTS ||
                length > message.size - limit) invalid()
            unmask(message, limit, length)
            limit += length
            if (final) break
        }
        // A browser sends exactly one complete v3 frame per binary message.
        if (!message.isFrame(0, limit)) invalid()
    }

    private fun unmask(buffer: ByteArray, start: Int, count: Int) {
        reader.readFully(mask)
        reader.readFully(buffer, start, count)
        for (i in 0 until count) {
            buffer[start + i] = (buffer[start + i].toInt() xor mask[i and 3].toInt()).toByte()
        }
    }
}

/** Wire flushes once per v3 frame. Keep server data and the reader's control responses indivisible. */
internal class WebSocketOutput(output: OutputStream) : OutputStream() {
    private val writer = DataOutputStream(output)
    private val pending by lazy(LazyThreadSafetyMode.NONE) { ByteArray(MAX_MESSAGE) }
    private var used = 0

    override fun write(value: Int) {
        if (used == pending.size) invalid()
        pending[used++] = value.toByte()
    }

    override fun write(bytes: ByteArray, off: Int, len: Int) {
        if (len > MAX_MESSAGE - used) invalid()
        // Wire normally passes its complete buffered frame. Consume it before Wire reuses the bytes.
        if (used == 0 && bytes.isFrame(off, len)) return frame(2, bytes, off, len)
        bytes.copyInto(pending, used, off, off + len)
        used += len
    }

    override fun flush() {
        if (used > 0) {
            if (!pending.isFrame(0, used)) invalid()
            frame(2, pending, 0, used)
            used = 0
        }
    }

    fun control(opcode: Int, data: ByteArray, length: Int) = frame(opcode, data, 0, length)

    @Synchronized
    private fun frame(opcode: Int, data: ByteArray, offset: Int, length: Int) {
        writer.writeByte(128 or opcode)
        when {
            length < 126 -> writer.writeByte(length)
            length <= 65535 -> {
                writer.writeByte(126)
                writer.writeShort(length)
            }
            else -> {
                writer.writeByte(127)
                writer.writeLong(length.toLong())
            }
        }
        writer.write(data, offset, length)
        writer.flush()
    }
}

private fun invalid(): Nothing = throw IOException("Invalid WebSocket frame")
