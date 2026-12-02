package com.memolight.android.backup

import android.graphics.BitmapFactory
import com.memolight.protocol.PHOTO_CHUNK_SIZE
import com.memolight.protocol.PhotoException
import com.memolight.protocol.PhotoFailure
import java.io.EOFException
import java.io.File
import java.io.InputStream
import java.io.RandomAccessFile

internal enum class PhotoFormat(val extension: String) {
    JPEG("jpg"), PNG("png"), HEIC("heic");

    companion object {
        private val PNG_END = byteArrayOf(0, 0, 0, 0, 0x49, 0x45, 0x4e, 0x44, 0xae.toByte(), 0x42, 0x60, 0x82.toByte())

        fun identify(file: File): PhotoFormat {
            val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(file.path, options)
            if (options.outWidth <= 0 || options.outHeight <= 0) unsupported()
            return try {
                when (options.outMimeType) {
                    "image/jpeg" -> JPEG.also { file.inputStream().use(::checkJpeg) }
                    "image/png" -> PNG.also { checkPng(file) }
                    "image/heic", "image/heif" -> HEIC.also { checkHeic(file) }
                    else -> unsupported()
                }
            } catch (_: EOFException) { unsupported() }
        }

        private fun checkPng(file: File) = RandomAccessFile(file, "r").use { input ->
            if (input.length() < PNG_END.size) unsupported()
            input.seek(input.length() - PNG_END.size)
            val trailer = ByteArray(PNG_END.size)
            input.readFully(trailer)
            if (!trailer.contentEquals(PNG_END)) unsupported()
        }

        internal fun checkJpeg(source: InputStream) {
            val input = JpegBlocks(source)
            if (input.read() != 0xff || input.read() != 0xd8) unsupported()
            var scanStarted = false
            while (input.findMarker()) {
                var marker = input.read()
                while (marker == 0xff) marker = input.read()
                when (marker) {
                    -1 -> unsupported()
                    0x00, 0x01, in 0xd0..0xd8 -> Unit
                    0xd9 -> {
                        if (!scanStarted) unsupported()
                        return
                    }
                    else -> {
                        val high = input.read()
                        val low = input.read()
                        if (high < 0 || low < 0) unsupported()
                        val length = (high shl 8) or low
                        // APP segments may contain complete EXIF thumbnails. Skip their payload.
                        if (length < 2 || !input.skip(length - 2)) unsupported()
                        if (marker == 0xda) scanStarted = true
                    }
                }
            }
            unsupported()
        }

        private class JpegBlocks(private val source: InputStream) {
            private val bytes = ByteArray(PHOTO_CHUNK_SIZE)
            private var position = 0
            private var limit = 0

            fun read(): Int = if (hasBytes()) bytes[position++].toInt() and 0xff else -1

            fun findMarker(): Boolean {
                while (hasBytes()) {
                    while (position < limit) {
                        if (bytes[position++] == 0xff.toByte()) return true
                    }
                }
                return false
            }

            fun skip(count: Int): Boolean {
                var remaining = count
                while (remaining > 0 && hasBytes()) {
                    val consumed = minOf(remaining, limit - position)
                    position += consumed
                    remaining -= consumed
                }
                return remaining == 0
            }

            private fun hasBytes(): Boolean {
                if (position < limit) return true
                position = 0
                limit = source.read(bytes)
                return limit > 0
            }
        }

        private fun checkHeic(file: File) = RandomAccessFile(file, "r").use { input ->
            val length = input.length()
            // Restrict the image container to the HEIC brands supported by the Apple library.
            val brandSize = input.readInt().toLong() and 0xffffffffL
            if (input.readInt() != 0x66747970 || brandSize !in 16L..minOf(length, 4096L)) unsupported()
            val majorBrand = input.readInt()
            input.readInt() // minor version
            val brands = setOf(0x68656963, 0x68656978, 0x6865696d, 0x68656973)
            var heic = majorBrand in brands
            while (input.filePointer + 4 <= brandSize) if (input.readInt() in brands) heic = true
            if (!heic) unsupported()
            var offset = 0L
            while (offset < length) {
                input.seek(offset)
                if (length - offset < 8) unsupported()
                val shortSize = input.readInt().toLong() and 0xffffffffL
                input.readInt()
                if (shortSize == 0L) return@use
                val header = if (shortSize == 1L) 16L else 8L
                val size = if (shortSize == 1L) input.readLong() else shortSize
                if (size !in header..(length - offset)) unsupported()
                offset += size
            }
        }

        private fun unsupported(): Nothing = throw PhotoException(PhotoFailure.UNSUPPORTED)
    }
}
