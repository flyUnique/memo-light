package com.memolight.protocol

import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.SocketTimeoutException
import java.time.Instant
import java.util.UUID
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout

class LanLinkTest {
    private val original = UUID.fromString("00112233-4455-4677-8899-aabbccddeeff")
    private val tagged = UUID.fromString("00112233-4455-8d01-8899-c0a8012ac351")
    private val peer = InetSocketAddress("192.168.1.42", 50001)
    private val advertised = InetSocketAddress("127.0.0.1", 9999)

    private fun link(address: String, prefix: Int = 24) = LanLink.from(InetAddress.getByName(address), prefix)
    private val local = assertNotNull(link("192.168.1.2"))
    private val candidate = LanInvitation(tagged, "", ByteArray(32), Instant.now().plusSeconds(120), Destination.Bonjour)

    @Test
    fun taggedIdEncodesNetworkOrderAndRemainsDiscoverableByLegacyPeers() {
        val host = assertNotNull(link("192.168.1.42"))
        assertEquals(tagged, host.serviceId(original, 50001))
        assertEquals(peer, local.destination(tagged))
        assertEquals(original, host.serviceId(original, 32767))
        assertEquals(original, host.serviceId(original, 65536))
        assertEquals(32768, local.destination(host.serviceId(original, 32768))?.port)
        assertEquals(65535, local.destination(host.serviceId(original, 65535))?.port)
    }

    @Test
    fun hintsRequirePrivateUsableAddressesInTheSameSubnet() {
        for (address in listOf("172.15.255.1", "172.32.0.2", "127.0.0.1", "100.64.0.1", "192.168.1.0",
            "192.168.1.255", "169.254.1.2", "::1", "2001:db8::1", "203.0.113.1")) assertNull(link(address))
        for (prefix in listOf(0, 7, 31, 32)) assertNull(link("10.0.0.1", prefix))
        assertNotNull(link("10.0.0.1", 8))
        assertNotNull(link("172.16.0.1", 30))
        assertNotNull(link("172.31.0.1", 30))
        for (suffix in listOf("c0a80102c351", "c0a80100c351", "c0a801ffc351", "c0a80201c351", "c0a8012a7fff", "7f000001c351")) {
            assertNull(local.destination(UUID.fromString("00112233-4455-8d01-8899-$suffix")))
        }
        assertNull(local.destination(original))
        assertNull(local.destination(UUID.fromString("00112233-4455-8d01-4899-c0a8012ac351")))
        assertNull(assertNotNull(link("192.168.1.2", 27)).destination(tagged))
        assertNull(assertNotNull(link("192.168.1.2", 8)).destination(UUID.fromString("00112233-4455-8d01-8899-c0000201c351")))
    }

    @Test
    fun staleHintRediscoversOnlyTheMatchingServiceAndRechecksTheNetworkBeforeRetry() = runBlocking {
        for (mode in listOf("found", "missing", "changed")) {
            val dials = mutableListOf<InetSocketAddress>()
            var network: LanLink? = local
            val result = runCatching {
                candidate.connectLocal({ network }, { name, deadline ->
                    assertEquals("Memolight-$tagged", name)
                    assertTrue(deadline > Instant.now())
                    if (mode == "changed") network = link("192.168.5.2")
                    if (mode == "found") listOf(advertised) else throw PairingException(PairingFailure.NETWORK)
                }) { endpoint, _ ->
                    dials.add(endpoint)
                    if (dials.size == 1) throw PairingException(PairingFailure.NETWORK)
                    endpoint
                }
            }
            if (mode == "changed") {
                assertEquals(PairingFailure.NETWORK, (result.exceptionOrNull() as PairingException).failure)
                assertEquals(listOf(peer), dials)
            } else {
                val expected = if (mode == "found") advertised else peer
                assertEquals(expected, result.getOrThrow())
                assertEquals(listOf(peer, expected), dials)
            }
        }
    }

    @Test
    fun identityMismatchAndCancellationNeverTryAnotherAddress() = runBlocking {
        val mismatch = assertFailsWith<PairingException> {
            candidate.connectLocal({ local }, { _, _ -> error("unexpected fallback") }) { endpoint, source ->
                assertEquals(peer, endpoint)
                assertEquals(InetAddress.getByName("192.168.1.2"), source)
                throw PairingException(PairingFailure.IDENTITY)
            }
        }
        assertEquals(PairingFailure.IDENTITY, mismatch.failure)
        assertFailsWith<CancellationException> {
            candidate.connectLocal({ local }, { _, _ -> error("unexpected fallback") }) { _, _ -> throw CancellationException() }
        }
        Unit
    }

    @Test
    fun lostResponseAfterHelloDoesNotResendTheCredentialToAnotherEndpoint() = withTestIdentity { context, pin ->
        ServerSocket(0, 1, IPV4_LOOPBACK).use { spare ->
            spare.soTimeout = 200
            withPeer(context, { wire ->
                assertEquals("hello", wire.control().name)
            }) { endpoint ->
                val error = assertFailsWith<PairingException> {
                    runBlocking {
                        withTimeout(3_000) {
                            LanConnection().use { client ->
                                client.joinLocal(invitation(pin), { error("Not a tagged invitation") }) { _, _ ->
                                    listOf(endpoint, InetSocketAddress(IPV4_LOOPBACK, spare.localPort))
                                }
                            }
                        }
                    }
                }
                assertEquals(PairingFailure.NETWORK, error.failure)
                assertFailsWith<SocketTimeoutException> { spare.accept().close() }
            }
        }
    }

    @Test
    fun nativeHostAdvertisesTaggedServiceButNearbyNeverExposesAnAddress() = withTestIdentity { context, pin ->
        val route = HostRoute.Lan(link = assertNotNull(link("192.168.1.42")))
        LanHost(context, pin, route).use { host ->
            host.start()
            val invitation = LanInvitation.parse(requireNotNull(host.invitationCode))
            assertEquals(host.serviceName, invitation.serviceName)
            if (host.localPort >= 32768) assertEquals(InetSocketAddress(peer.address, host.localPort), local.destination(invitation.id))
        }
        LanHost(context, pin, route, nearby = true).use { host ->
            host.start()
            assertNull(local.destination(NearbyOffer.parse(host.nearbyPayload()).id))
        }
    }
}
