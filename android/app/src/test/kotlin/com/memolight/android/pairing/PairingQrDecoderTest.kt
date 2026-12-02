package com.memolight.android.pairing

import com.google.zxing.BarcodeFormat
import com.google.zxing.qrcode.QRCodeWriter
import java.nio.ByteBuffer
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

class PairingQrDecoderTest {
    @Test
    fun readsAnInvitationFromRowsWithPadding() {
        val code = "memolight-backup:2:example|relay|local.test|443"
        val decoder = PairingQrDecoder()
        assertEquals(code, decoder.read(qr(code), 200, 200, 224))
        assertNull(decoder.read(qr("https://example.com"), 200, 200, 224))
    }

    private fun qr(code: String): ByteBuffer {
        val matrix = QRCodeWriter().encode(code, BarcodeFormat.QR_CODE, 200, 200)
        return ByteBuffer.allocate(224 * 200).apply {
            for (row in 0 until 200) for (column in 0 until 200) {
                put(row * 224 + column, if (matrix[column, row]) 0 else 0xff.toByte())
            }
        }
    }
}
