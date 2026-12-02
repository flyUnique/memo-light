package com.memolight.android.backup

import com.memolight.protocol.BatchProgress
import com.memolight.protocol.PairingChannel
import com.memolight.protocol.PhotoStage
import kotlin.test.Test
import kotlin.test.assertEquals

class OutgoingProgressTest {
    @Test
    fun `interrupted device keeps confirmed counts from the same attempt`() {
        val attempt = Any()
        val initial = BatchProgress(total = 4, stored = 1)
        val interrupted = PairedDevice(
            id = 1,
            channel = PairingChannel.LAN,
            connected = false,
            outgoing = OutgoingPhase.INTERRUPTED,
            outgoingProgress = initial,
            outgoingAttempt = attempt,
        )
        val confirmed = initial.copy(skipped = 1)
        val updated = interrupted.reportOutgoingProgress(attempt, confirmed)
        assertEquals(interrupted.copy(outgoingProgress = confirmed), updated)
        assertEquals(updated, updated.reportOutgoingProgress(attempt, initial))
        assertEquals(updated, updated.reportOutgoingProgress(attempt, confirmed.copy(stage = PhotoStage.TRANSFERRING)))

        val retry = updated.copy(outgoingAttempt = Any())
        assertEquals(retry, retry.reportOutgoingProgress(attempt, confirmed))
        val newSelection = updated.copy(outgoing = null, outgoingProgress = null, outgoingAttempt = null)
        assertEquals(newSelection, newSelection.reportOutgoingProgress(attempt, confirmed))
    }
}
