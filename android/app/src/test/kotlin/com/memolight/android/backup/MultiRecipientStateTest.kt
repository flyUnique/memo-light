package com.memolight.android.backup

import com.memolight.protocol.PairingChannel
import kotlin.test.Test
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class MultiRecipientStateTest {
    @Test
    fun `only checked connected devices count for submission and the pairing limit`() {
        val connected = List(MAX_PAIRED_DEVICES) { PairedDevice(it + 1, PairingChannel.LAN, selected = false) }
        val offline = PairedDevice(MAX_PAIRED_DEVICES + 1, PairingChannel.LAN, connected = false)
        val full = BackupUiState(connection = ConnectionPhase.READY, devices = connected + offline, selectionCount = 1)
        assertFalse(full.canAddDevice)
        assertFalse(full.canStart)
        assertTrue(full.canRetry)
        assertFalse(full.copy(connection = ConnectionPhase.CONFIRM).canRetry)
        assertFalse(full.copy(incoming = IncomingOffer(1, 1)).canRetry)
        assertFalse(full.copy(devices = listOf(connected.first().copy(receiving = true))).canRetry)
        val available = full.copy(devices = connected.dropLast(1).map { it.copy(selected = true) } + offline)
        assertTrue(available.canAddDevice)
        assertTrue(available.canStart)
    }
}
