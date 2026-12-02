package com.memolight.android.backup

import com.memolight.protocol.PairingChannel
import kotlin.test.Test
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class InvitationLifecycleTest {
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
