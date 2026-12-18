package com.memolight.desktop.pairing

import com.memolight.protocol.HostRoute
import com.memolight.protocol.LanInvitation
import com.memolight.protocol.NearbyOffer
import com.memolight.protocol.NearbyStream
import com.memolight.protocol.PairingChannel
import com.memolight.protocol.PairingException
import com.memolight.protocol.PairingFailure
import com.memolight.desktop.storage.SecretProtection
import com.sun.jna.Platform
import java.io.Closeable
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.file.Files
import java.time.Instant
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.io.path.createTempDirectory
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assume.assumeTrue

class DesktopPairingTest {
    private val loopback = InetAddress.getByName("127.0.0.1")

    @Test
    fun protectedIdentitySurvivesReopenAndPreservesCorruptBytes() = withDirectory { directory ->
        val created = DesktopIdentity.load(directory, FixtureProtection)
        val reopened = DesktopIdentity.load(directory, FixtureProtection)
        assertContentEquals(created.fingerprint, reopened.fingerprint)
        val corrupt = byteArrayOf(12, 42)
        val identity = directory.resolve("identity-v1.bin")
        assertTrue(Files.size(identity) > corrupt.size)
        Files.write(identity, corrupt)
        assertFailsWith<IOException> { DesktopIdentity.load(directory, FixtureProtection) }
        assertContentEquals(corrupt, Files.readAllBytes(identity))
    }

    @Test
    fun simultaneousIdentityCreationPublishesOneFingerprint() = withDirectory { directory ->
        runBlocking {
            val first = async(Dispatchers.IO) { DesktopIdentity.load(directory, FixtureProtection).fingerprint }
            val second = async(Dispatchers.IO) { DesktopIdentity.load(directory, FixtureProtection).fingerprint }
            assertContentEquals(first.await(), second.await())
        }
    }

    @Test
    fun windowsPersistsTheIdentityWithRealDpapi() = withDirectory { directory ->
        assumeTrue(Platform.isWindows())
        val original = DesktopIdentity.load(directory)
        assertContentEquals(original.fingerprint, DesktopIdentity.load(directory).fingerprint)
    }

    @Test
    fun lanDiscoveryFiltersOnlyTheActualTailnetPrefixes() {
        val addresses = mapOf(
            "100.63.255.255" to false, "100.64.0.0" to true, "100.127.255.255" to true,
            "100.128.0.0" to false, "fd7a:115c:a1e0::1" to true, "fd7a:115c:a1e1::1" to false,
        )
        addresses.forEach { (address, expected) -> assertEquals(expected, isTailnetAddress(InetAddress.getByName(address))) }
    }

    @Test
    fun hintsUseOnlyRecognizablePhysicalWifiOrEthernetAdapters() {
        for (name in listOf("eth0", "enp0s3", "wlan1", "wlp2s0", "en0", "Wi-Fi", "Ethernet 2")) {
            assertTrue(supportsLanHint(name, ""), name)
        }
        for ((name, display) in listOf("wwan0" to "Mobile", "utun1" to "", "eth1" to "Virtual adapter",
            "eth2" to "Bluetooth PAN", "wlan3" to "Tailscale", "custom" to "Unknown")) {
            assertFalse(supportsLanHint(name, display), name)
        }
    }

    @Test
    fun localInvitationUsesTheAdvertisedEndpointAndKeepsTheAcceptedConnection() = withDirectory { directory ->
        runBlocking {
            withTimeout(15_000) {
                val services = FixtureLan()
                val desktop = DesktopPairing(directory, FixtureProtection, services)
                val invitation = CompletableDeferred<String>()
                val server = async { desktop.host(HostRoute.Lan(loopback)) { code, _, _ -> invitation.complete(code) } }
                val code = invitation.await()
                assertEquals(PairingChannel.LAN, LanInvitation.parse(code).channel)
                // A locally stale candidate is discovered, but changing the expiry cannot fool the host.
                val stale = code.substringBeforeLast(':') + ":" + Instant.now().minusSeconds(180).epochSecond
                assertEquals(PairingFailure.EXPIRED, assertFailsWith<PairingException> { desktop.join(stale) }.failure)
                assertEquals(LanInvitation.parse(code).serviceName, services.resolvedName)
                desktop.join(code).use { client ->
                    server.await().use { receiver ->
                        assertEquals(LanInvitation.parse(code).serviceName, services.resolvedName)
                        assertTrue(services.removed.await())
                        val approves = async(Dispatchers.IO) { client.approve() }
                        receiver.approve()
                        approves.await()
                    }
                }
            }
        }
    }

    @Test
    fun cancellingLocalInvitationWithdrawsServiceAndClosesListener() = withDirectory { directory ->
        runBlocking {
            withTimeout(15_000) {
                val services = FixtureLan()
                val desktop = DesktopPairing(directory, FixtureProtection, services)
                val waiting = CompletableDeferred<Unit>()
                val pending = launch { desktop.host(HostRoute.Lan(loopback)) { _, _, _ -> waiting.complete(Unit) } }
                waiting.await()
                val endpoint = services.endpoint
                pending.cancelAndJoin()
                assertTrue(services.removed.await())
                assertFailsWith<IOException> { Socket().use { it.connect(endpoint, 500) } }
            }
        }
    }

    @Test
    fun bluetoothBridgeStaysOpenForTheAcceptedPairingAndIsClosedWithIt() = withDirectory { directory ->
        runBlocking {
            withTimeout(15_000) {
                val desktop = DesktopPairing(directory, FixtureProtection, FixtureLan())
                val offer = CompletableDeferred<Pair<NearbyOffer, () -> Socket>>()
                val closed = AtomicBoolean()
                val server = async {
                    desktop.hostBluetooth(
                        publish = { payload, _, bridge ->
                            offer.complete(NearbyOffer.parse(payload) to bridge)
                            Closeable { closed.set(true) }
                        },
                        onWaiting = {},
                    )
                }
                val (invitation, openSocket) = offer.await()
                assertEquals(PairingChannel.BLUETOOTH, invitation.channel)
                assertEquals(PairingFailure.BLUETOOTH, assertFailsWith<PairingException> {
                    desktop.joinNearby(invitation)
                }.failure)
                desktop.joinBluetooth(invitation) { LoopbackStream(openSocket) }.use { client ->
                    server.await().use { receiver ->
                        assertNotNull(receiver.transport)
                        assertFalse(closed.get())
                        assertEquals(client.verificationCode, receiver.verificationCode)
                        val approves = async(Dispatchers.IO) { client.connection.approve() }
                        receiver.connection.approve()
                        approves.await()
                    }
                    assertTrue(closed.get())
                }
            }
        }
    }

    private inline fun withDirectory(block: (java.nio.file.Path) -> Unit) {
        val directory = createTempDirectory("memolight-identity-test-")
        try {
            block(directory)
        } finally {
            directory.toFile().deleteRecursively()
        }
    }

    private class FixtureLan : DesktopLanServices {
        lateinit var endpoint: InetSocketAddress
        lateinit var name: String
        var resolvedName: String? = null
        val removed = CompletableDeferred<Boolean>()

        override suspend fun publish(name: String, port: Int, bindAddress: InetAddress?): Closeable {
            this.name = name
            endpoint = InetSocketAddress(bindAddress, port)
            return Closeable { removed.complete(true) }
        }

        override suspend fun resolve(name: String, expiresAt: Instant): List<InetSocketAddress> {
            assertTrue(expiresAt > Instant.now())
            resolvedName = name
            assertEquals(this.name, name)
            return listOf(endpoint)
        }
    }

    private object FixtureProtection : SecretProtection {
        override fun protect(bytes: ByteArray, context: ByteArray): ByteArray = transform(bytes)
        override fun unprotect(bytes: ByteArray, context: ByteArray): ByteArray = transform(bytes)
        private fun transform(bytes: ByteArray): ByteArray =
            ByteArray(bytes.size) { index -> (bytes[index].toInt() xor 0x5a).toByte() }
    }

    private class LoopbackStream(private val open: () -> Socket) : NearbyStream {
        private lateinit var socket: Socket
        override fun connect() { socket = open() }
        override val inputStream get() = socket.getInputStream()
        override val outputStream get() = socket.getOutputStream()
        override fun close() { if (::socket.isInitialized) socket.close() }
    }
}
