package com.memolight.android.pairing

import com.memolight.protocol.PairingChannel
import com.memolight.protocol.PairingException
import com.memolight.protocol.PairingFailure
import kotlin.test.Test
import kotlin.test.assertFailsWith
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertNull

class NearbyAdvertisementTest {
    @Test
    fun `only retry a transient offer read once before joining`() = runBlocking {
        var attempts = 0
        val offer = readNearbyOffer { fallback ->
            assertEquals(attempts > 0, fallback)
            if (++attempts == 1) throw bluetoothFailure()
            "offer"
        }
        assertEquals("offer", offer)
        assertEquals(2, attempts)
        for (error in listOf(bluetoothFailure(), PairingException(PairingFailure.INVALID_CODE),
            PairingException(PairingFailure.EXPIRED), SecurityException(), CancellationException())) {
            attempts = 0
            assertEquals(error, assertFailsWith<Exception> { readNearbyOffer<Unit> { attempts++; throw error } })
            val retry = error is PairingException && error.failure in setOf(PairingFailure.BLUETOOTH, PairingFailure.INVALID_CODE)
            assertEquals(if (retry) 2 else 1, attempts)
        }
    }

    @Test
    fun `scan response identifies the invitation and its current channel`() {
        assertEquals("MLAB12CDL", nearbyAdvertisement("AB12CD", PairingChannel.LAN).decodeToString())
        assertEquals("MLAB12CDB", nearbyAdvertisement("AB12CD", PairingChannel.BLUETOOTH).decodeToString())
    }

    @Test
    fun `GATT reads fail outside the payload and return only the requested ATT range`() {
        val payload = byteArrayOf(1, 2, 3, 4, 5)
        assertContentEquals(byteArrayOf(3, 4), readNearbyPayload(payload, offset = 2, mtu = 3))
        assertContentEquals(byteArrayOf(5), readNearbyPayload(payload, offset = 4, mtu = 3))
        assertContentEquals(byteArrayOf(), readNearbyPayload(payload, offset = 5, mtu = 3))
        assertNull(readNearbyPayload(payload, offset = 6, mtu = 3))
        assertNull(readNearbyPayload(payload, offset = -1, mtu = 3))
        assertNull(readNearbyPayload(payload, offset = 0, mtu = 0))
    }
}
