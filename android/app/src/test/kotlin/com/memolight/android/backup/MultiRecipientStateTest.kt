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
        val available = full.copy(devices = connected.dropLast(1).map { it.copy(selected = true) } + offline)
        assertTrue(available.canAddDevice)
        assertTrue(available.canStart)
    }

    @Test
    fun `retry targets only its connected idle peer while other transfers or pairing continue`() {
        val failed = PairedDevice(1, PairingChannel.LAN, outgoing = OutgoingPhase.DECLINED)
        val sending = PairedDevice(2, PairingChannel.LAN, outgoing = OutgoingPhase.SENDING)
        val receiving = PairedDevice(3, PairingChannel.BLUETOOTH, receiving = true)
        val offline = PairedDevice(4, PairingChannel.LAN, connected = false, outgoing = OutgoingPhase.INTERRUPTED)
        val state = BackupUiState(
            connection = ConnectionPhase.CONFIRM,
            devices = listOf(failed, sending, receiving, offline),
            selectionCount = 1,
            incoming = IncomingOffer(5, 1),
        )
        assertTrue(state.canRetry(failed.id))
        assertFalse(state.canRetry(sending.id))
        assertFalse(state.canRetry(receiving.id))
        assertFalse(state.canRetry(offline.id))
        assertFalse(state.copy(incoming = IncomingOffer(failed.id, 1)).canRetry(failed.id))
    }

    @Test
    fun `accepting a confirmation leaves the next peer eligible to request consent`() {
        val receiving = PairedDevice(1, PairingChannel.LAN, receiving = true)
        val other = PairedDevice(2, PairingChannel.LAN)
        val queued = PairedDevice(3, PairingChannel.LAN, outgoing = OutgoingPhase.QUEUED)
        val state = BackupUiState(devices = listOf(receiving, other, queued))
        assertTrue(state.canReviewIncoming(other.id))
        assertFalse(state.canReviewIncoming(receiving.id))
        assertFalse(state.canReviewIncoming(queued.id))
        assertFalse(state.copy(incoming = IncomingOffer(receiving.id, 2)).canReviewIncoming(other.id))
    }
}
