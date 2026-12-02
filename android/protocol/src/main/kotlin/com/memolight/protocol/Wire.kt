package com.memolight.protocol

import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.longOrNull

internal const val SESSION_VERSION = 3
const val PHOTO_CHUNK_SIZE = 64 * 1024
internal const val IO_TIMEOUT_MS = 30_000

internal class ProtocolException : IOException("Invalid backup protocol data")

internal class Control private constructor(val json: JsonObject) {
    val name = json.keys.singleOrNull() ?: throw ProtocolException()
    val fields = json[name] as? JsonObject ?: throw ProtocolException()

    fun string(key: String): String = (fields[key] as? JsonPrimitive)?.takeIf { it.isString }?.content
        ?: throw ProtocolException()

    fun long(key: String): Long = (fields[key] as? JsonPrimitive)?.takeUnless { it.isString }?.longOrNull
        ?: throw ProtocolException()

    fun integer(key: String): Int = long(key).let {
        if (it !in Int.MIN_VALUE.toLong()..Int.MAX_VALUE.toLong()) throw ProtocolException()
        it.toInt()
    }

    fun boolean(key: String): Boolean = (fields[key] as? JsonPrimitive)?.takeUnless { it.isString }?.booleanOrNull
        ?: throw ProtocolException()

    fun check(expected: String, id: String) {
        if (name != expected || !id.equals(string("id"), ignoreCase = true)) throw ProtocolException()
    }

    companion object {
        fun of(name: String, vararg fields: Pair<String, JsonElement>) =
            Control(JsonObject(mapOf(name to JsonObject(mapOf(*fields)))))

        fun decode(json: String): Control {
            val document = try { Json.parseToJsonElement(json) } catch (_: SerializationException) { throw ProtocolException() }
            return Control(document as? JsonObject ?: throw ProtocolException())
        }
    }
}

internal sealed interface Frame {
    data class Message(val control: Control) : Frame
    data class Bytes(val data: ByteArray, val length: Int) : Frame
}

/** One reader owns a stream. Writes hold a lock for one full frame. */
internal class Wire(
    input: InputStream,
    output: OutputStream,
    private val readTimeout: (Int) -> Unit = {},
) {
    private val reader = DataInputStream(input)
    private val writer = DataOutputStream(BufferedOutputStream(output, PHOTO_CHUNK_SIZE + FRAME_HEADER_SIZE))
    private var photoBuffer: ByteArray? = null

    /** Consume byte frames synchronously, before the next read reuses their buffer. */
    fun read(firstByteTimeout: Int = 0): Frame {
        readTimeout(firstByteTimeout)
        val kind = reader.readUnsignedByte()
        readTimeout(IO_TIMEOUT_MS)
        val length = reader.readInt()
        val limit = when (kind) {
            CONTROL -> CONTROL_LIMIT
            BYTES -> PHOTO_CHUNK_SIZE
            else -> throw ProtocolException()
        }
        if (length !in 1..limit) throw ProtocolException()
        if (kind == BYTES) {
            val bytes = photoBuffer ?: ByteArray(PHOTO_CHUNK_SIZE).also { photoBuffer = it }
            reader.readFully(bytes, 0, length)
            return Frame.Bytes(bytes, length)
        }
        val bytes = ByteArray(length)
        reader.readFully(bytes)
        val json = try { bytes.decodeToString(throwOnInvalidSequence = true) } catch (_: java.nio.charset.CharacterCodingException) {
            throw ProtocolException()
        }
        return Frame.Message(Control.decode(json))
    }

    fun control(firstByteTimeout: Int = 0): Control =
        (read(firstByteTimeout) as? Frame.Message)?.control ?: throw ProtocolException()

    fun send(message: Control) {
        val bytes = message.json.toString().encodeToByteArray()
        if (bytes.size !in 1..CONTROL_LIMIT) throw ProtocolException()
        write(CONTROL, bytes, bytes.size)
    }

    fun send(bytes: ByteArray, length: Int) {
        if (length !in 1..minOf(bytes.size, PHOTO_CHUNK_SIZE)) throw ProtocolException()
        write(BYTES, bytes, length)
    }

    @Synchronized
    private fun write(kind: Int, bytes: ByteArray, length: Int) {
        writer.writeByte(kind)
        writer.writeInt(length)
        writer.write(bytes, 0, length)
        writer.flush()
    }

    private companion object {
        const val CONTROL = 1
        const val BYTES = 2
        const val CONTROL_LIMIT = 16 * 1024
        const val FRAME_HEADER_SIZE = 5
    }
}
