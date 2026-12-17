package com.memolight.android.pairing

import com.memolight.protocol.PairingChannel
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class PairingHostSettingsTest {
    @Test
    fun relayFieldsAndTailnetDraftAreValidatedIndependently() {
        val saved = PairingHostSettings(relayHost = "relay.example.org", relayPort = 65535, relayKeySaved = true)
        val draft = RelaySettingsDraft("RELAY.example.org.", "65535")
        assertTrue(draft.hasSavedKey(saved))
        assertEquals(65535, draft.portNumber)
        for (invalid in listOf("0", "65536", "655359", "+1", "4a3")) {
            assertNull(draft.copy(port = invalid).portNumber)
            assertFalse(draft.copy(port = invalid).hasSavedKey(saved))
        }
        assertFalse(draft.copy(host = "new.example.org").hasSavedKey(saved))
        assertNull(draft.copy(host = "http://relay.example.org").normalizedHost)
        assertTrue(draft.copy(accessKey = "A".repeat(64)).keyValid)
        assertFalse(draft.copy(accessKey = "A".repeat(65)).keyValid)
        assertTrue(TailnetSettingsDraft("100.64.0.1").valid)
        assertFalse(TailnetSettingsDraft("192.168.0.1").valid)
    }

    @Test
    fun `hosting requests use saved parameters and require an endpoint-bound relay key`() {
        val empty = PairingHostSettings()
        assertNotNull(empty.request(PairingChannel.LAN))
        assertNotNull(empty.request(PairingChannel.BLUETOOTH))
        assertNull(empty.request(PairingChannel.TAILSCALE))
        assertNull(empty.request(PairingChannel.RELAY))

        val tailnet = empty.copy(tailnetAddress = "100.64.0.1")
        assertEquals("100.64.0.1", tailnet.request(PairingChannel.TAILSCALE)?.tailnetAddress)
        val relay = tailnet.copy(relayHost = "relay.example.org", relayPort = 8443)
        assertNull(relay.request(PairingChannel.RELAY))
        val saved = relay.copy(relayKeySaved = true)
        assertEquals(8443, saved.request(PairingChannel.RELAY)?.relayPort)
        assertTrue(saved.hasRelayKey("RELAY.example.org", 8443))
        assertFalse(saved.hasRelayKey("relay.example.org", 443))
        assertFalse(saved.hasRelayKey("other.example.org", 8443))
    }
}
