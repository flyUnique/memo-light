package com.memolight.desktop

import com.memolight.protocol.PairingChannel
import kotlin.test.Test
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class WorkspaceStateTest {
    @Test
    fun sendingRequiresSelectionAndAnIdleSelectedConnection() {
        val target = DeviceState(1, PairingChannel.LAN)
        val ready = WorkspaceState(devices = listOf(target), selectedCount = 2)
        assertTrue(ready.canSend)
        assertFalse(ready.copy(selectedCount = 0).canSend)
        assertFalse(ready.copy(devices = listOf(target.copy(selected = false))).canSend)
        assertFalse(ready.copy(devices = listOf(target.copy(connected = false))).canSend)
        assertFalse(ready.copy(devices = listOf(target.copy(sending = true))).canSend)
    }

    @Test
    fun activeBatchesKeepSelectionAndReceivingDevicesOutOfSendTargets() {
        val idle = DeviceState(1, PairingChannel.LAN)
        val receiving = DeviceState(2, PairingChannel.RELAY, receiving = true)
        val workbench = WorkspaceState(devices = listOf(idle, receiving), selectedCount = 2)
        assertTrue(workbench.canSend)
        assertTrue(workbench.canChoose)
        val sending = workbench.copy(devices = listOf(idle.copy(sending = true), receiving))
        assertFalse(sending.canSend)
        assertFalse(sending.canChoose)
    }
    @Test
    fun onlyTheDeviceWithAnIncomingRequestLosesItsRetryAction() {
        val first = DeviceState(1, PairingChannel.LAN, canRetry = true)
        val second = DeviceState(2, PairingChannel.RELAY, canRetry = true)
        val workbench = WorkspaceState(devices = listOf(first, second), selectedCount = 1, incoming = Incoming(1, 1))
        assertFalse(workbench.canRetry(first))
        assertTrue(workbench.canRetry(second))
    }

    @Test
    fun anIdlePeerCanRetryWhileOtherPeersAreSendingOrReceiving() {
        val retry = DeviceState(1, PairingChannel.LAN, canRetry = true)
        val sending = DeviceState(2, PairingChannel.LAN, sending = true, canRetry = true)
        val receiving = DeviceState(3, PairingChannel.RELAY, receiving = true)
        val workbench = WorkspaceState(devices = listOf(retry, sending, receiving), selectedCount = 1)
        assertFalse(workbench.canChoose)
        assertFalse(workbench.canRetry(sending))
        assertTrue(workbench.canRetry(retry))
    }
}
