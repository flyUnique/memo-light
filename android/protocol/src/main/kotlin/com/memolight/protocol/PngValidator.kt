package com.memolight.protocol

import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.util.zip.CRC32

/** One validator per original. Feed the same blocks used to stage the photo, then call [finish]. */
class PngValidator {
    private enum class Phase { SIGNATURE, HEADER, IHDR, DATA, CRC, END, OTHER }

    private var phase = Phase.SIGNATURE
    private val field = ByteBuffer.allocate(13).apply { limit(8) }
    private val crc = CRC32()
    private var type = 0
    private var remaining = 0
    private var hasHeader = false
    private var hasData = false

    /** Consumes only the valid prefix synchronously. The caller can reuse the buffer on return. */
    fun update(bytes: ByteArray, count: Int) {
        require(count in 0..bytes.size)
        var offset = 0
        while (offset < count) {
            when (phase) {
                Phase.OTHER -> return
                Phase.END -> unsupported() // Even a second, well-formed IEND is trailing content.
                Phase.DATA -> {
                    val size = minOf(remaining, count - offset)
                    crc.update(bytes, offset, size)
                    offset += size
                    remaining -= size
                    if (remaining == 0) expect(Phase.CRC, 4)
                }
                else -> {
                    val size = minOf(field.remaining(), count - offset)
                    field.put(bytes, offset, size)
                    offset += size
                    if (!field.hasRemaining()) consumeField()
                }
            }
        }
    }

    /** Returns false for other signatures. A recognized, malformed PNG throws [PhotoException]. */
    fun finish(): Boolean = when (phase) {
        Phase.END -> true
        Phase.OTHER, Phase.SIGNATURE -> false
        else -> unsupported()
    }

    private fun expect(next: Phase, size: Int) {
        phase = next
        field.clear().limit(size)
    }

    private fun consumeField() {
        field.flip()
        when (phase) {
            Phase.SIGNATURE -> if (hasSignature(field.array())) expect(Phase.HEADER, 8) else phase = Phase.OTHER
            Phase.HEADER -> {
                remaining = field.int
                type = field.int
                if (remaining < 0 || (!hasHeader && type != IHDR)) unsupported()
                crc.reset()
                crc.update(field.array(), 4, 4)
                when (type) {
                    IHDR -> if (hasHeader || remaining != 13) unsupported()
                    ACTL -> unsupported() // Animated PNG.
                    IDAT -> if (remaining > 0) hasData = true
                    IEND -> if (!hasData || remaining != 0) unsupported()
                }
                when {
                    type == IHDR -> expect(Phase.IHDR, 13)
                    remaining == 0 -> expect(Phase.CRC, 4)
                    else -> phase = Phase.DATA
                }
            }
            Phase.IHDR -> {
                if (!validHeader()) unsupported()
                hasHeader = true
                crc.update(field.array(), 0, 13)
                expect(Phase.CRC, 4)
            }
            Phase.CRC -> {
                if (field.int != crc.value.toInt()) unsupported()
                if (type == IEND) phase = Phase.END else expect(Phase.HEADER, 8)
            }
            else -> error("Unexpected PNG field")
        }
    }

    private fun validHeader(): Boolean {
        val bytes = field.array()
        return field.int > 0 && field.int > 0 && bytes[10] == 0.toByte() && bytes[11] == 0.toByte() &&
            bytes[12].toInt() in 0..1 && when (bytes[9].toInt()) {
                0 -> bytes[8] in listOf<Byte>(1, 2, 4, 8, 16)
                2, 4, 6 -> bytes[8] in listOf<Byte>(8, 16)
                3 -> bytes[8] in listOf<Byte>(1, 2, 4, 8)
                else -> false
            }
    }

    companion object {
        private const val IHDR = 0x49484452
        private const val ACTL = 0x6163544c
        private const val IDAT = 0x49444154
        private const val IEND = 0x49454e44

        /** Detects PNG from the first eight bytes, independent of names and MIME metadata. */
        fun hasSignature(bytes: ByteArray): Boolean =
            bytes.size >= 8 && ByteBuffer.wrap(bytes).long == 0x89504e470d0a1a0auL.toLong()

        /** Verifies a received file from offset zero. The caller owns and closes [input]. */
        fun check(input: RandomAccessFile) {
            val validator = PngValidator()
            val buffer = ByteArray(PHOTO_CHUNK_SIZE)
            input.seek(0)
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                if (count == 0) unsupported()
                validator.update(buffer, count)
            }
            if (!validator.finish()) unsupported()
        }

        private fun unsupported(): Nothing = throw PhotoException(PhotoFailure.UNSUPPORTED)
    }
}
