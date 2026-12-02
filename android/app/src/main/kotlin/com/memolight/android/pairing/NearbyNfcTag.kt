package com.memolight.android.pairing

import android.nfc.NdefMessage
import android.nfc.NdefRecord
import android.nfc.Tag
import android.nfc.tech.Ndef

internal object NearbyNfcTag {
    private const val MARKER = "memolight-nearby:1"

    fun matches(tag: Tag): Boolean =
        Ndef.get(tag)?.cachedNdefMessage?.records?.any { record ->
            record.tnf == NdefRecord.TNF_WELL_KNOWN && record.type.contentEquals(NdefRecord.RTD_TEXT) &&
                matchesText(record.payload)
        } == true

    private fun matchesText(payload: ByteArray): Boolean {
        if (payload.isEmpty() || (payload[0].toInt() and 0xc0) != 0) return false
        val textStart = 1 + (payload[0].toInt() and 0x3f)
        return textStart < payload.size && payload.copyOfRange(textStart, payload.size).contentEquals(MARKER.encodeToByteArray())
    }

    fun write(tag: Tag): Boolean {
        val ndef = Ndef.get(tag) ?: return false
        val marker = NdefMessage(NdefRecord.createTextRecord("en", MARKER))
        ndef.use {
            it.connect()
            val previous = it.ndefMessage
            if (!it.isWritable || it.maxSize < marker.toByteArray().size ||
                previous?.records?.any { record -> record.tnf != NdefRecord.TNF_EMPTY } == true
            ) return false
            it.writeNdefMessage(marker)
        }
        return true
    }
}
