package com.memolight.protocol

import java.time.Instant
import java.util.Base64
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

class NearbyOfferTest {
    private val now = Instant.ofEpochSecond(1_800_000_000)
    private val fixture = Json.parseToJsonElement(
        requireNotNull(javaClass.getResourceAsStream("/nearby-v1.json")).bufferedReader().use { it.readText() },
    ).jsonObject
    private val payload = fixture.getValue("offer").jsonPrimitive.content

    @Test
    fun canonicalOfferProducesTheSharedVerificationCode() {
        val offer = NearbyOffer.parse(payload.encodeToByteArray(), now)
        assertEquals(129, offer.psm)
        assertEquals("Memolight-00112233-4455-6677-8899-aabbccddeeff", offer.serviceName)
        val nonce = Base64.getDecoder().decode(fixture.getValue("nonce").jsonPrimitive.content)
        assertEquals(fixture.getValue("code").jsonPrimitive.content, offer.verificationCode(nonce))
    }

    @Test
    fun displayIdUsesTheFirstSixUppercaseHexDigits() {
        val canonical = NearbyOffer.parse(payload.encodeToByteArray(), now)
        assertEquals(fixture.getValue("displayId").jsonPrimitive.content, canonical.displayId)
        val mixedHex = payload.replace("00112233", "ab12cd33")
        assertEquals("AB12CD", NearbyOffer.parse(mixedHex.encodeToByteArray(), now).displayId)
    }

    @Test
    fun nearbyCandidatesKeepTheOriginalExpiryForVerificationByTheHost() {
        val data = payload.encodeToByteArray()
        val expiry = NearbyOffer.parse(data, now).expiresAt
        assertEquals(expiry, NearbyOffer.parseForJoin(data, expiry.plusSeconds(300)).expiresAt)
        assertEquals(PairingFailure.EXPIRED, assertFailsWith<PairingException> {
            NearbyOffer.parseForJoin(data, expiry.plusSeconds(86_400))
        }.failure)
    }

    @Test
    fun rejectsMalformedAndExpiredOffers() {
        for (invalid in listOf(payload.replace("|129", "|256"), payload.replace("aabb", "AABB"), "$payload\n", payload.replace("h8=", "h8"))) {
            assertEquals(PairingFailure.INVALID_CODE, assertFailsWith<PairingException> {
                NearbyOffer.parse(invalid.encodeToByteArray(), now)
            }.failure)
        }
        val offer = NearbyOffer.parse(payload.encodeToByteArray(), now)
        assertEquals(PairingFailure.EXPIRED, assertFailsWith<PairingException> {
            NearbyOffer.parse(payload.encodeToByteArray(), offer.expiresAt)
        }.failure)
    }
}
