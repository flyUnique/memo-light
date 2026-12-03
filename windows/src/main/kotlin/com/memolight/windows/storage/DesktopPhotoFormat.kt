package com.memolight.windows.storage

import com.memolight.protocol.PHOTO_CHUNK_SIZE
import com.memolight.protocol.PhotoException
import com.memolight.protocol.PhotoFailure
import java.io.EOFException
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.file.Path
import java.util.zip.CRC32

internal enum class DesktopPhotoFormat(val extension: String) {
    JPEG("jpg"), PNG("png"), HEIC("heic");

    companion object {
        private val PNG_SIGNATURE = byteArrayOf(0x89.toByte(), 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a)
        private val HEIC_BRANDS = setOf(0x68656963, 0x68656978, 0x6865696d, 0x68656973)
        private val JPEG_FRAMES = setOf(0xc0, 0xc1, 0xc2, 0xc3, 0xc5, 0xc6, 0xc7, 0xc9, 0xca, 0xcb, 0xcd, 0xce, 0xcf)
        private const val IHDR = 0x49484452
        private const val IDAT = 0x49444154
        private const val IEND = 0x49454e44
        private const val FTYP = 0x66747970
        private const val META = 0x6d657461
        private const val HDLR = 0x68646c72
        private const val PITM = 0x7069746d
        private const val IINF = 0x69696e66
        private const val ILOC = 0x696c6f63
        private const val IPRP = 0x69707270
        private const val MDAT = 0x6d646174
        private const val IDAT_BOX = 0x69646174

        fun identify(file: Path): DesktopPhotoFormat = try {
            RandomAccessFile(file.toFile(), "r").use { input ->
                val signature = ByteArray(8).also(input::readFully)
                input.seek(0)
                when {
                    signature[0] == 0xff.toByte() && signature[1] == 0xd8.toByte() ->
                        JPEG.also { checkJpeg(input) }
                    signature.contentEquals(PNG_SIGNATURE) -> PNG.also { checkPng(input) }
                    ByteBuffer.wrap(signature).getInt(4) == FTYP -> HEIC.also { checkHeic(input) }
                    else -> unsupported()
                }
            }
        } catch (_: EOFException) {
            unsupported()
        }

        private fun checkJpeg(input: RandomAccessFile) {
            val bytes = JpegInput(input)
            if (bytes.byte() != 0xff || bytes.byte() != 0xd8) unsupported()
            var foundFrame = false
            var foundScan = false
            var foundImageData = false
            while (true) {
                val skipped = bytes.skipToMarker() ?: break
                if (skipped) {
                    if (!foundScan) unsupported()
                    foundImageData = true
                }
                var marker = bytes.byte()
                while (marker == 0xff) marker = bytes.byte()
                when (marker) {
                    0xd9 -> {
                        if (!foundImageData) unsupported()
                        return
                    }
                    -1, 0xd8 -> unsupported()
                    0x00 -> if (foundScan) foundImageData = true else unsupported()
                    0x01, in 0xd0..0xd7 -> Unit
                    else -> {
                        val segment = bytes.u16() - 2
                        if (segment < 0) unsupported()
                        if (marker in JPEG_FRAMES) {
                            if (segment < 6) unsupported()
                            bytes.skip(1) // Precision
                            if (bytes.u16() == 0 || bytes.u16() == 0) unsupported()
                            val components = bytes.byte()
                            if (components <= 0 || segment != 6 + 3 * components) unsupported()
                            bytes.skip(segment - 6)
                            foundFrame = true
                        } else {
                            if (marker == 0xda) {
                                if (!foundFrame || segment < 4) unsupported()
                                foundScan = true
                            }
                            bytes.skip(segment)
                        }
                    }
                }
            }
            unsupported()
        }

        private class JpegInput(private val input: RandomAccessFile) {
            private val block = ByteArray(PHOTO_CHUNK_SIZE)
            private var size = 0
            private var index = 0

            fun byte(): Int = if (refill()) block[index++].toInt() and 0xff else -1

            fun u16(): Int {
                val high = byte()
                val low = byte()
                if (high < 0 || low < 0) unsupported()
                return (high shl 8) or low
            }

            // Return whether there was image data before the marker, or null at EOF.
            fun skipToMarker(): Boolean? {
                var skipped = false
                while (refill()) {
                    while (index < size) {
                        if (block[index++] == 0xff.toByte()) return skipped
                        skipped = true
                    }
                }
                return null
            }

            fun skip(count: Int) {
                var left = count
                while (left > 0) {
                    if (!refill()) unsupported()
                    val amount = minOf(left, size - index)
                    index += amount
                    left -= amount
                }
            }

            private fun refill(): Boolean {
                if (index < size) return true
                if (size < 0) return false
                size = input.read(block)
                index = 0
                return size > 0
            }
        }

        private fun checkPng(input: RandomAccessFile) {
            val buffer = ByteArray(PHOTO_CHUNK_SIZE)
            val crc = CRC32()
            var offset = 8L
            val limit = input.length()
            var imageBytes = 0L
            input.seek(offset)
            while (limit - offset >= 12L) {
                val length = input.readInt().toLong()
                val type = input.readInt()
                if (length !in 0L..(limit - offset - 12L)) unsupported()
                if (offset == 8L && type != IHDR) unsupported()
                when (type) {
                    IHDR -> if (offset != 8L || length != 13L) unsupported()
                    IDAT -> imageBytes += length
                    IEND -> if (length != 0L || imageBytes == 0L || limit - offset != 12L) unsupported()
                }
                crc.reset()
                for (shift in 24 downTo 0 step 8) crc.update(type ushr shift)
                var remaining = length
                while (remaining > 0) {
                    val count = minOf(remaining, buffer.size.toLong()).toInt()
                    input.readFully(buffer, 0, count)
                    if (type == IHDR && !validPngHeader(buffer)) unsupported()
                    crc.update(buffer, 0, count)
                    remaining -= count
                }
                if (crc.value != (input.readInt().toLong() and 0xffffffffL)) unsupported()
                if (type == IEND) return
                offset += length + 12L
            }
            unsupported()
        }

        private fun validPngHeader(bytes: ByteArray): Boolean {
            val data = ByteBuffer.wrap(bytes)
            return data.int > 0 && data.int > 0 && bytes[10] == 0.toByte() && bytes[11] == 0.toByte() &&
                bytes[12].toInt() in 0..1 && when (bytes[9].toInt()) {
                    0 -> bytes[8] in listOf<Byte>(1, 2, 4, 8, 16)
                    2, 4, 6 -> bytes[8] in listOf<Byte>(8, 16)
                    3 -> bytes[8] in listOf<Byte>(1, 2, 4, 8)
                    else -> false
                }
        }

        private data class Box(val type: Int, val payload: Long, val end: Long)

        private fun box(input: RandomAccessFile, offset: Long, limit: Long): Box {
            if (limit - offset < 8) unsupported()
            input.seek(offset)
            val short = input.readInt().toLong() and 0xffffffffL
            val type = input.readInt()
            val size = when (short) {
                0L -> limit - offset
                1L -> {
                    if (limit - offset < 16) unsupported()
                    input.readLong()
                }
                else -> short
            }
            val header = if (short == 1L) 16 else 8
            if (size !in header.toLong()..(limit - offset)) unsupported()
            return Box(type, offset + header, offset + size)
        }

        private fun checkHeic(input: RandomAccessFile) {
            val limit = input.length()
            val brand = box(input, 0, limit)
            if (brand.type != FTYP || brand.end - brand.payload !in 8L..4096L ||
                (brand.end - brand.payload) % 4 != 0L
            ) unsupported()
            input.seek(brand.payload)
            var supported = input.readInt() in HEIC_BRANDS
            input.readInt() // Minor version
            while (input.filePointer < brand.end) if (input.readInt() in HEIC_BRANDS) supported = true
            if (!supported) unsupported()
            var metadata = false
            var data = false
            var offset = brand.end
            while (offset < limit) {
                val next = box(input, offset, limit)
                when (next.type) {
                    META -> {
                        if (metadata || next.end - next.payload < 4) unsupported()
                        var child = next.payload + 4 // FullBox version and flags
                        var handler = false
                        val requiredItems = mutableSetOf(PITM, IINF, ILOC, IPRP)
                        while (child < next.end) {
                            val item = box(input, child, next.end)
                            val count = item.end - item.payload
                            when (item.type) {
                                HDLR -> {
                                    if (count < 12) unsupported()
                                    input.seek(item.payload + 8)
                                    handler = input.readInt() == 0x70696374 // pict
                                }
                                PITM, IINF, ILOC -> if (count >= 6) requiredItems.remove(item.type) else unsupported()
                                IPRP -> if (count >= 8) requiredItems.remove(item.type) else unsupported()
                                IDAT_BOX -> data = data || count > 0
                            }
                            child = item.end
                        }
                        if (!handler || requiredItems.isNotEmpty()) unsupported()
                        metadata = true
                    }
                    MDAT -> data = data || next.end > next.payload
                }
                offset = next.end
            }
            if (!metadata || !data) unsupported()
        }

        private fun unsupported(): Nothing = throw PhotoException(PhotoFailure.UNSUPPORTED)
    }
}
