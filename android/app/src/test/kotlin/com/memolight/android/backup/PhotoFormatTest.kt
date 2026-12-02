package com.memolight.android.backup

import com.memolight.protocol.PhotoException
import com.memolight.protocol.PhotoFailure
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith

class PhotoFormatTest {
    @Test
    fun acceptsJpegWithMarkerAndSegmentLengthAcrossAReadBoundary() {
        for (offset in 65_533..65_536) {
            checkJpeg(
                exifBefore(offset) + scan + jpegBytes(0x45, 0xff, 0x00, 0xd9, 0xff, 0xd1, 0xff, 0xff, 0xd9, 0xfe),
            )
        }
    }

    @Test
    fun rejectsTruncatedMarkersAndEmbeddedEndMarkers() {
        val header = exifBefore(65_535)
        val invalidImages = listOf(
            header + jpegBytes(0xff, 0xd9),
            header + jpegBytes(0xff, 0xda, 0x00),
            header + jpegBytes(0xff, 0xda, 0x00, 0x01, 0xff, 0xd9),
            header + jpegBytes(0xff, 0xda, 0x00, 0x20, 0xff, 0xd9),
            header + scan + jpegBytes(0xff),
            header + scan + jpegBytes(0xff, 0x00, 0xd9),
        )
        for ((index, image) in invalidImages.withIndex()) {
            assertEquals(PhotoFailure.UNSUPPORTED, assertFailsWith<PhotoException>("fixture $index") { checkJpeg(image) }.failure)
        }
    }

    private val scan = jpegBytes(0xff, 0xda, 0x00, 0x03, 0x2a)

    private fun exifBefore(offset: Int): ByteArray {
        val length = offset - 4
        val header = jpegBytes(0xff, 0xd8, 0xff, 0xe1, length shr 8, length)
        val payload = ByteArray(length - 2)
        jpegBytes(0xff, 0xd8, 0xff, 0xda, 0x00, 0x02, 0xff, 0xd9).copyInto(payload)
        return header + payload
    }

    private fun jpegBytes(vararg values: Int): ByteArray = ByteArray(values.size) { values[it].toByte() }

    private fun checkJpeg(image: ByteArray) = image.inputStream().use(PhotoFormat.Companion::checkJpeg)
}
