package com.memolight.desktop.nearby

import java.nio.file.Files
import java.nio.file.Path
import java.time.Instant
import java.util.Base64
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull

class DesktopNearbyTest {
    private val now = Instant.ofEpochSecond(2_000_000_000)

    @Test
    fun differentServicesDistinguishDesktopGattFromOtherBluetoothInvitations() {
        val lan = requireNotNull(NearbyCandidate.parse(packet("L", 0), now))
        assertEquals("111111", lan.offer.displayId)
        assertEquals(false, lan.isDesktopGatt)

        val direct = requireNotNull(NearbyCandidate.parse(packet("W", DESKTOP_GATT_PSM), now))
        assertEquals(true, direct.isDesktopGatt)
        assertNull(NearbyCandidate.parse(packet("L", DESKTOP_GATT_PSM), now))
        assertNull(NearbyCandidate.parse(packet("L", 128), now))
        assertNull(NearbyCandidate.parse(packet("W", 0), now))
    }

    @Test
    fun rejectsExpiredOversizedAndUnparseableOffers() {
        assertNull(NearbyCandidate.parse(packet("L", 0, expires = now), now))
        assertNull(NearbyCandidate.parse("L 123 R ${"A".repeat(200)}", now))
        assertNull(NearbyCandidate.parse(packet("W", DESKTOP_GATT_PSM).replace("123", "999999999999999"), now))
    }

    @Test
    fun processExitReportsLossWhileClosingPublicationDoesNot() = runBlocking {
        if (!Files.isExecutable(Path.of("/bin/sh"))) return@runBlocking
        val directory = Files.createTempDirectory("memolight-nearby-test")
        val helper = directory.resolve("helper")
        val stop = directory.resolve("helper.stop")
        try {
            Files.writeString(helper, """
                #!/bin/sh
                printf 'READY\n'
                while [ ! -f "$0.stop" ]; do sleep 0.05; done
                exit 3
            """.trimIndent())
            val nearby = DesktopNearby(listOf("/bin/sh", helper.toString()))
            val expiry = Instant.ofEpochSecond(Instant.now().epochSecond + 90)
            val payload = Base64.getDecoder().decode(packet("L", 0, expiry).substringAfterLast(' '))
            val exited = CompletableDeferred<Unit>()
            nearby.publish(payload, expiry) { exited.complete(Unit) }.use {
                Files.createFile(stop)
                withTimeout(5_000) { exited.await() }
            }
            Files.delete(stop)
            val closed = CompletableDeferred<Unit>()
            nearby.publish(payload, expiry) { closed.complete(Unit) }.close()
            assertNull(withTimeoutOrNull(200) { closed.await() })
        } finally {
            Files.deleteIfExists(stop)
            Files.deleteIfExists(helper)
            Files.deleteIfExists(directory)
        }
    }

    private fun packet(kind: String, psm: Int, expires: Instant = now.plusSeconds(90)): String {
        val pin = Base64.getEncoder().encodeToString(ByteArray(32))
        val value = "memolight-nearby:1:11111111-2222-3333-4444-555555555555|$pin|${expires.epochSecond}|$psm"
        return "$kind 123 R ${Base64.getEncoder().encodeToString(value.encodeToByteArray())}"
    }
}
