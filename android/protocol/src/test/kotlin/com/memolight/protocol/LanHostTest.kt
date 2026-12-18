package com.memolight.protocol

import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.time.Clock
import java.time.Duration
import java.util.Base64
import java.util.concurrent.Executors
import java.util.concurrent.ExecutionException
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class LanHostTest {
    private val loopback = InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1))

    @Test
    fun invalidTokenLeavesInvitationAvailableAndSuccessfulHelloConsumesIt() = withTestIdentity { context, fingerprint ->
        LanHost(context, fingerprint, HostRoute.Lan(loopback)).use { host ->
            host.start()
            val endpoint = InetSocketAddress(loopback, host.localPort)
            val code = requireNotNull(host.invitationCode)
            assertTrue(code.startsWith("memolight-backup:1:"))
            val invitation = LanInvitation.parse(code)
            assertEquals(host.serviceName, invitation.serviceName)
            val wrongToken = code.split(':').toMutableList().apply {
                this[3] = Base64.getEncoder().encodeToString(ByteArray(32))
            }.joinToString(":")
            val workers = Executors.newFixedThreadPool(2)
            try {
                val accepting = workers.submit<HostedPairing> { host.accept() }
                assertEquals(PairingFailure.INVALID_CODE, assertFailsWith<PairingException> {
                    LanConnection().use { it.join(LanInvitation.parse(wrongToken), endpoint) }
                }.failure)
                LanConnection().use { client ->
                    client.join(invitation, endpoint)
                    val paired = accepting.get(5, TimeUnit.SECONDS)
                    assertNull(paired.verificationCode)
                    paired.connection.use { accepted ->
                        host.close()
                        assertFailsWith<PairingException> { LanConnection().use { it.join(invitation, endpoint) } }
                        val clientApproval = workers.submit { client.approve() }
                        assertFailsWith<TimeoutException> { clientApproval.get(150, TimeUnit.MILLISECONDS) }
                        accepted.approve()
                        clientApproval.get(5, TimeUnit.SECONDS)
                    }
                }
            } finally {
                workers.shutdownNow()
            }
        }
    }

    @Test
    fun clockCheckDoesNotConsumeOrAlterASingleUseInvitation() = withTestIdentity { context, fingerprint ->
        val fast = Clock.offset(Clock.systemUTC(), Duration.ofMinutes(5))
        LanHost(context, fingerprint, HostRoute.Lan(loopback)).use { host ->
            host.start()
            val endpoint = InetSocketAddress(loopback, host.localPort)
            val code = requireNotNull(host.invitationCode)
            val worker = Executors.newSingleThreadExecutor()
            try {
                val accepting = worker.submit<HostedPairing> { host.accept() }
                for (field in listOf(2, 3, 5)) {
                    val changed = code.split(':').toMutableList()
                    changed[field] = when (field) {
                        2 -> java.util.UUID.randomUUID().toString()
                        3 -> Base64.getEncoder().encodeToString(ByteArray(32))
                        else -> (host.expiresAt.epochSecond - 1).toString()
                    }
                    val failure = assertFailsWith<PairingException> {
                        val wrong = LanInvitation.parseForJoin(changed.joinToString(":"), fast.instant())
                        LanConnection(null, null, clock = fast).use { it.join(wrong, endpoint) }
                    }
                    assertEquals(if (field == 3) PairingFailure.INVALID_CODE else PairingFailure.EXPIRED, failure.failure)
                    assertFalse(accepting.isDone)
                }
                val invitation = LanInvitation.parseForJoin(code, fast.instant())
                LanConnection(null, null, clock = fast).use { client ->
                    client.join(invitation, endpoint)
                    accepting.get(5, TimeUnit.SECONDS).connection.use {
                        assertEquals(host.displayId, client.displayId)
                        assertFailsWith<PairingException> { LanConnection().use { it.join(invitation, endpoint) } }
                    }
                }
            } finally {
                worker.shutdownNow()
            }
        }
    }

    @Test
    fun nearbyInvitationsUseTheSameVerificationCodeInBothRoutes() = withTestIdentity { context, fingerprint ->
        for ((route, psm) in listOf(HostRoute.Lan(loopback) to 0, HostRoute.Bluetooth to 129)) {
            val fast = Clock.offset(Clock.systemUTC(), Duration.ofMinutes(5))
            LanHost(context, fingerprint, route, nearby = true).use { host ->
                host.start()
                assertNull(host.invitationCode)
                val offer = NearbyOffer.parseForJoin(host.nearbyPayload(psm), fast.instant())
                assertEquals(host.displayId, offer.displayId)
                assertEquals(psm, offer.psm)
                val workers = Executors.newSingleThreadExecutor()
                try {
                    val accepting = workers.submit<HostedPairing> { host.accept() }
                    LanConnection(null, null, clock = fast).use { client ->
                        val endpoint = InetSocketAddress(loopback, host.localPort)
                        val code = client.joinNearby(offer, endpoint) {
                            nearbyStream(host::openBluetoothBridge)
                        }
                        val paired = accepting.get(5, TimeUnit.SECONDS)
                        paired.connection.use {
                            assertTrue(Regex("[0-9A-F]{4}(?:-[0-9A-F]{4}){3}").matches(code))
                            assertEquals(code, paired.verificationCode)
                            assertEquals(offer.displayId, it.displayId)
                            assertEquals(it.displayId, client.displayId)
                        }
                    }
                } finally {
                    workers.shutdownNow()
                }
            }
        }
    }

    @Test
    fun ordinaryLoopbackCannotClaimABluetoothInvitation() = withTestIdentity { context, fingerprint ->
        LanHost(context, fingerprint, HostRoute.Bluetooth).use { host ->
            host.start()
            val offer = NearbyOffer.parse(host.nearbyPayload(129))
            val endpoint = InetSocketAddress(loopback, host.localPort)
            val worker = Executors.newSingleThreadExecutor()
            try {
                val accepting = worker.submit<HostedPairing> { host.accept() }
                val failure = assertFailsWith<PairingException> {
                    LanConnection().use { client ->
                        client.joinNearby(offer) {
                            nearbyStream { Socket().apply { connect(endpoint, PAIRING_TIMEOUT_MS) } }
                        }
                    }
                }
                assertEquals(PairingFailure.BLUETOOTH, failure.failure)
                assertFalse(accepting.isDone)
                host.openBluetoothBridge().use { bridge ->
                    host.close()
                    assertTrue(bridge.isClosed)
                }
            } finally {
                host.close()
                worker.shutdownNow()
            }
        }
    }

    @Test
    fun cancellationReleasesAnIdleCandidateAndTheListeningPort() = withTestIdentity { context, fingerprint ->
        LanHost(context, fingerprint, HostRoute.Lan(loopback)).use { host ->
            host.start()
            val workers = Executors.newSingleThreadExecutor()
            try {
                val accepting = workers.submit<HostedPairing> { host.accept() }
                val endpoint = InetSocketAddress(loopback, host.localPort)
                Socket().use { candidate ->
                    candidate.soTimeout = 2_000
                    candidate.connect(endpoint)
                    host.close()
                    assertFailsWith<ExecutionException> { accepting.get(2, TimeUnit.SECONDS) }
                    assertFailsWith<java.io.IOException> { Socket().use { it.connect(endpoint, 500) } }
                }
            } finally {
                workers.shutdownNow()
            }
        }
    }

    @Test
    fun expiredInvitationClosesTheListenerAndReportsExpiry() = withTestIdentity { context, fingerprint ->
        LanHost(context, fingerprint, HostRoute.Lan(loopback), false, null, 2).use { host ->
            host.start()
            val workers = Executors.newSingleThreadExecutor()
            try {
                val endpoint = InetSocketAddress(loopback, host.localPort)
                val accepting = workers.submit<HostedPairing> { host.accept() }
                val failure = assertFailsWith<ExecutionException> { accepting.get(4, TimeUnit.SECONDS) }.cause
                assertEquals(PairingFailure.EXPIRED, (failure as PairingException).failure)
                assertFailsWith<java.io.IOException> { Socket().use { it.connect(endpoint, 500) } }
            } finally {
                workers.shutdownNow()
            }
        }
    }

    private fun nearbyStream(openSocket: () -> Socket) = object : NearbyStream {
        private lateinit var socket: Socket
        override val inputStream get() = socket.getInputStream()
        override val outputStream get() = socket.getOutputStream()
        override fun connect() { socket = openSocket() }
        override fun close() { if (::socket.isInitialized) socket.close() }
    }
}
