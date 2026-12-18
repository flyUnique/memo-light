package com.memolight.desktop.nearby

import com.memolight.desktop.DesktopWorkspace
import com.memolight.desktop.PairingPhase
import com.memolight.protocol.PairingException
import com.memolight.protocol.PairingFailure
import java.nio.file.Files
import java.nio.file.Path
import java.time.Instant
import java.util.Base64
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertFailsWith
import kotlin.test.assertTrue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withContext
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
    fun acceptsOnlyRecentLocalCandidatesForPinnedClockChecks() {
        val skewed = now.minusSeconds(180)
        assertEquals(skewed, NearbyCandidate.parse(packet("L", 0, expires = skewed), now)?.offer?.expiresAt)
        assertEquals(skewed, NearbyCandidate.parse(packet("W", DESKTOP_GATT_PSM, expires = skewed), now)?.offer?.expiresAt)
        assertNull(NearbyCandidate.parse(packet("L", 0, expires = now.minusSeconds(86_400)), now))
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

    @Test
    fun unresponsiveHelperEndsDiscoveryAndPublicationButHonorsCallerCancellation() = runBlocking {
        if (!Files.isExecutable(Path.of("/bin/sh"))) return@runBlocking
        val nearby = DesktopNearby(listOf("/bin/sh", "-c", "exec sleep 5"), discoveryTimeoutMs = 180, publishTimeoutMs = 180)
        val expiry = Instant.ofEpochSecond(Instant.now().epochSecond + 90)
        val payload = Base64.getDecoder().decode(packet("L", 0, expiry).substringAfterLast(' '))
        val failed = assertFailsWith<PairingException> { nearby.publish(payload, expiry) {} }
        assertEquals(PairingFailure.BLUETOOTH, failed.failure)
        assertNull(withTimeoutOrNull(40) { nearby.discover() })
        val directory = Files.createTempDirectory("memolight-timeout")
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
        val workspace = DesktopWorkspace(scope, directory, nearby = nearby)
        try {
            withTimeout(5_000) {
                withContext(Dispatchers.Main) { workspace.findNearby() }
                val ended = workspace.state.first { it.pairing?.feedback != null }.pairing!!
                assertEquals(PairingPhase.DISCOVERING, ended.phase)
                assertTrue(ended.feedback!!.contains("配对码"))
                withContext(Dispatchers.Main) {
                    workspace.findNearby()
                    assertNull(workspace.state.value.pairing?.feedback)
                    workspace.cancelPairing(keepEntry = true)
                    assertEquals(PairingPhase.ENTRY, workspace.state.value.pairing?.phase)
                    assertNull(workspace.state.value.pairing?.feedback)
                }
            }
        } finally {
            withContext(Dispatchers.Main) { workspace.shutdown() }
            scope.cancel()
            directory.toFile().deleteRecursively()
        }
    }

    private fun packet(kind: String, psm: Int, expires: Instant = now.plusSeconds(90)): String {
        val pin = Base64.getEncoder().encodeToString(ByteArray(32))
        val value = "memolight-nearby:1:11111111-2222-3333-4444-555555555555|$pin|${expires.epochSecond}|$psm"
        return "$kind 123 R ${Base64.getEncoder().encodeToString(value.encodeToByteArray())}"
    }
}
