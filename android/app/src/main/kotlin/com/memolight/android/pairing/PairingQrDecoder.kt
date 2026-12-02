package com.memolight.android.pairing

import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.ReaderException
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import java.nio.ByteBuffer

/** Holds a reusable luminance buffer while the camera analyzer is active. */
internal class PairingQrDecoder {
    private val reader = QRCodeReader()
    private val hints = mapOf(DecodeHintType.TRY_HARDER to true)
    private var luminance = ByteArray(0)

    fun read(plane: ByteBuffer, width: Int, height: Int, rowStride: Int): String? {
        if (width !in 1..3840 || height !in 1..2160 || rowStride < width) return null
        if ((height - 1) * rowStride.toLong() + width > plane.remaining()) return null
        if (luminance.size != width * height) luminance = ByteArray(width * height)
        val buffer = plane.duplicate()
        val start = buffer.position()
        for (row in 0 until height) {
            buffer.position(start + row * rowStride)
            buffer.get(luminance, row * width, width)
        }
        val source = PlanarYUVLuminanceSource(luminance, width, height, 0, 0, width, height, false)
        return try {
            reader.decode(BinaryBitmap(HybridBinarizer(source)), hints).text.takeIf {
                it.startsWith("memolight-backup:")
            }
        } catch (_: ReaderException) {
            // Most frames have no readable pairing code.
            null
        }
    }
}
