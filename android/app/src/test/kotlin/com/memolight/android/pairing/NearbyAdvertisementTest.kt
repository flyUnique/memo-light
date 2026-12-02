package com.memolight.android.pairing

import com.memolight.protocol.PairingChannel
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertNull

class NearbyAdvertisementTest {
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
