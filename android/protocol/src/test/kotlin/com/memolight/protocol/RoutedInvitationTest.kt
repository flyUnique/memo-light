package com.memolight.protocol

import java.time.Instant
import java.util.Base64
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith

class RoutedInvitationTest {
    private val now = Instant.ofEpochSecond(1_800_000_000)
    private val key = Base64.getEncoder().encodeToString(ByteArray(32))
    private val ticket = Base64.getEncoder().encodeToString(ByteArray(32) { 42 })
    private val prefix = "memolight-backup:2:655c5b82-409e-4c0a-8a0c-41a6f1225e01|$key|$key|1800000120|"

    @Test
    fun acceptsBothNumericTailnetAddressFamiliesAndAnIndependentRelayTicket() {
        for (route in listOf("tailscale|100.64.0.2|443", "tailscale|fd7a:115c:a1e0::2|42011", "relay|Relay.Example.COM.|443|$ticket")) {
            val invitation = LanInvitation.parse(prefix + route, now)
            assertEquals(now.plusSeconds(120), invitation.expiresAt)
        }
    }

    @Test
    fun onlyLocalJoinCandidatesMayCheckAClockDifferenceUnderOneDay() {
        val code = "memolight-backup:1:655c5b82-409e-4c0a-8a0c-41a6f1225e01:$key:$key:1800000120"
        val expiry = now.plusSeconds(120)
        val fast = expiry.plusSeconds(300)
        assertEquals(PairingFailure.EXPIRED, assertFailsWith<PairingException> { LanInvitation.parse(code, fast) }.failure)
        assertEquals(expiry, LanInvitation.parseForJoin(code, fast).expiresAt)
        assertEquals(fast.plusSeconds(15), localJoinDeadline(expiry, fast))
        assertEquals(expiry, LanInvitation.parseForJoin(code, expiry.plusSeconds(86_399)).expiresAt)
        assertEquals(PairingFailure.EXPIRED, assertFailsWith<PairingException> {
            LanInvitation.parseForJoin(code, expiry.plusSeconds(86_400))
        }.failure)
        for (route in listOf("tailscale|100.64.0.2|443", "relay|example.com|443|$ticket")) {
            assertEquals(PairingFailure.EXPIRED, assertFailsWith<PairingException> {
                LanInvitation.parseForJoin(prefix + route, expiry)
            }.failure)
        }
    }

    @Test
    fun rejectsUnexpectedAddressesOrMalformedRouteFields() {
        for (route in listOf(
            "tailscale|100.63.0.2|443", "tailscale|100.128.0.2|443",
            "tailscale|fd7a:115c:a1e1::2|443", "tailscale|100.064.0.2|443",
            "tailscale|:::fd7a:115c:a1e0::2|443", "tailscale|mac.test.ts.net|443",
            "tailscale|127.0.0.1|443", "tailscale|100.64.0.2|65536",
            "relay|a..example|443|$ticket", "relay|host:443|443|$ticket",
            "relay|0x7f000001|443|$ticket", "relay|9.999.99.99|443|$ticket",
            "relay|example.com|0|$ticket", "relay|example.com|443|bad",
            "relay|example.com|443|$ticket|extra",
        )) {
            val error = assertFailsWith<PairingException> { LanInvitation.parse(prefix + route, now) }
            assertEquals(PairingFailure.INVALID_CODE, error.failure, route)
        }
    }
}
