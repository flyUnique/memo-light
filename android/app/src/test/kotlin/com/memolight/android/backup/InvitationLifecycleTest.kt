package com.memolight.android.backup

import com.memolight.android.pairing.PublishedInvitation
import com.memolight.protocol.PairingChannel
import java.time.Instant
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class InvitationLifecycleTest {
    @Test
    fun `countdown shows the last partial second and cannot go below zero`() {
        val deadline = Instant.parse("2026-12-03T04:05:00Z")
        val invitation = PublishedInvitation("TEST", "synthetic", deadline)
        assertEquals(120L, invitation.secondsRemaining(deadline.minusSeconds(120)))
        assertEquals(1L, invitation.secondsRemaining(deadline.minusMillis(5)))
        assertEquals(0L, invitation.secondsRemaining(deadline))
        assertEquals(0L, invitation.secondsRemaining(deadline.plusSeconds(1)))
    }

    @Test
    fun `only published remote invitations survive switching apps`() {
        val waiting = BackupUiState(connection = ConnectionPhase.WAITING_FOR_DEVICE)
        assertFalse(waiting.copy(channel = PairingChannel.TAILSCALE).withdrawInvitationOnBackground)
        assertFalse(waiting.copy(channel = PairingChannel.RELAY).withdrawInvitationOnBackground)
        assertTrue(waiting.copy(channel = PairingChannel.LAN).withdrawInvitationOnBackground)
        assertTrue(waiting.copy(channel = PairingChannel.BLUETOOTH).withdrawInvitationOnBackground)
        assertTrue(waiting.copy(connection = ConnectionPhase.STARTING_INVITATION, channel = PairingChannel.RELAY)
            .withdrawInvitationOnBackground)
        assertFalse(waiting.copy(connection = ConnectionPhase.CONFIRM, channel = PairingChannel.LAN)
            .withdrawInvitationOnBackground)
    }
}
