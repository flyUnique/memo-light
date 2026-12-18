package com.memolight.protocol

import java.io.Closeable
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.security.GeneralSecurityException
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import java.time.Clock
import java.time.Instant
import java.util.Base64
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory
import javax.net.ssl.X509TrustManager
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonPrimitive

/** Joins exactly one invitation. [close] is safe from another thread and releases blocked I/O. */
class LanConnection internal constructor(
    private val relayFactory: SSLSocketFactory?,
    private val tailnetLoopback: InetAddress?,
    private val resources: ConnectionResources = ConnectionResources(),
    private val clock: Clock = Clock.systemUTC(),
) : Closeable {
    constructor() : this(null, null)

    /** Available once the invitation has been accepted. This public hint is not proof of identity. */
    lateinit var displayId: String
        private set
    internal var commitWindow = 1
        private set
    internal var bodyReceipts = false
        private set
    private var pairingChannel: PairingChannel = PairingChannel.LAN
    private val joining = AtomicBoolean()
    internal lateinit var wire: Wire
        private set

    /** Blocking operation. The caller supplies the discovered endpoint for LAN and owns cancellation. */
    fun join(invitation: LanInvitation, lanEndpoint: InetSocketAddress? = null) {
        joinCode(invitation) {
            val transport = when (val route = invitation.destination) {
                Destination.Bonjour -> resources.connect(lanEndpoint ?: throw PairingException(PairingFailure.NETWORK))
                is Destination.Tailnet -> resources.connect(
                    tailnetLoopback?.let { InetSocketAddress(it, route.endpoint.port) } ?: route.endpoint,
                )
                is Destination.Relay -> RelayTunnel.open(
                    invitation, route, relayFactory ?: SSLContext.getDefault().socketFactory, resources,
                )
            }
            pinnedSocket(transport, invitation.fingerprint, resources)
        }
    }

    /**
     * Joins an ordinary LAN code using a checked local address hint or exact service discovery.
     * Both callbacks run off the UI thread. Cancellation closes pending sockets. The caller owns
     * this connection after success and must still request approval. No credential is retried.
     */
    suspend fun joinLocal(
        invitation: LanInvitation,
        currentLink: () -> LanLink?,
        discover: suspend (String, Instant) -> List<InetSocketAddress>,
    ) {
        require(invitation.channel == PairingChannel.LAN)
        try {
            withContext(Dispatchers.IO) {
                val socket = withTimeoutOrNull(PAIRING_TIMEOUT_MS.toLong()) {
                    invitation.connectLocal(currentLink, discover) { endpoint, source ->
                        val attempt = resources.own(ConnectionResources())
                        try {
                            cancellable(attempt) {
                                pinnedSocket(attempt.connect(endpoint, source), invitation.fingerprint, attempt)
                            }
                        } catch (error: IOException) {
                            attempt.close()
                            if (error is PairingException) throw error
                            throw PairingException(PairingFailure.NETWORK)
                        }
                    }
                } ?: throw PairingException(PairingFailure.NETWORK)
                cancellable(resources) { joinCode(invitation) { socket } }
            }
        } catch (error: Exception) {
            withContext(NonCancellable + Dispatchers.IO) { close() }
            if (error is PairingException) throw error
            if (error is IOException || error is GeneralSecurityException || error is SecurityException) {
                throw PairingException(PairingFailure.NETWORK)
            }
            throw error
        }
    }

    private fun joinCode(invitation: LanInvitation, open: () -> SSLSocket) {
        joinDevice(
            invitation.channel, invitation.id, invitation.expiresAt,
            Control.of("hello", "version" to JsonPrimitive(SESSION_VERSION), "token" to JsonPrimitive(invitation.token)),
            open,
        )
        displayId = invitation.displayId
    }

    /**
     * Blocking nearby pairing. Supply a discovered endpoint for LAN or a stream factory for Bluetooth.
     * The returned code must be compared on both devices before calling [approve].
     */
    fun joinNearby(
        offer: NearbyOffer,
        lanEndpoint: InetSocketAddress? = null,
        openStream: (() -> NearbyStream)? = null,
    ): String {
        val nonce = ByteArray(32).also { SecureRandom().nextBytes(it) }
        joinDevice(
            offer.channel, offer.id, offer.expiresAt,
            Control.of(
                "nearbyHello", "version" to JsonPrimitive(SESSION_VERSION),
                "nonce" to JsonPrimitive(Base64.getEncoder().encodeToString(nonce)),
            ),
        ) {
            val socket = if (offer.psm == 0) {
                resources.connect(lanEndpoint ?: throw PairingException(PairingFailure.NETWORK))
            } else {
                val transport = resources.own(openStream?.invoke() ?: throw PairingException(PairingFailure.BLUETOOTH))
                transport.connect()
                resources.bridge(transport.inputStream, transport.outputStream, transport.writeSize)
            }
            pinnedSocket(socket, offer.fingerprint, resources)
        }
        displayId = offer.displayId
        return offer.verificationCode(nonce)
    }

    private fun pinnedSocket(transport: Socket, fingerprint: ByteArray, owner: ConnectionResources): SSLSocket {
        val trust = DeviceTrust(fingerprint)
        val context = SSLContext.getInstance("TLSv1.3").apply { init(null, arrayOf(trust), null) }
        val socket = owner.own(
            context.socketFactory.createSocket(transport, "memolight-device", transport.port, true) as SSLSocket,
        )
        socket.soTimeout = PAIRING_TIMEOUT_MS
        socket.enabledProtocols = arrayOf("TLSv1.3")
        try {
            socket.startHandshake()
        } catch (error: IOException) {
            if (trust.mismatch) throw PairingException(PairingFailure.IDENTITY)
            throw error
        }
        if (!trust.verified) throw PairingException(PairingFailure.IDENTITY)
        return socket
    }

    private fun joinDevice(
        channel: PairingChannel,
        id: UUID,
        expiresAt: Instant,
        hello: Control,
        open: () -> SSLSocket,
    ) {
        check(joining.compareAndSet(false, true))
        pairingChannel = channel
        try {
            checkCandidate(channel, expiresAt)
            val made = open()
            val needsCheck = checkCandidate(channel, expiresAt)
            val deadline = System.nanoTime() + PAIRING_TIMEOUT_MS * 1_000_000L
            var awaitingHello = true
            wire = Wire(made.inputStream, made.outputStream) { timeout ->
                made.soTimeout = if (awaitingHello) {
                    val remaining = (deadline - System.nanoTime()) / 1_000_000L
                    if (remaining <= 0) throw java.net.SocketTimeoutException()
                    minOf(timeout, remaining.toInt())
                } else timeout
            }
            if (needsCheck) verifyInvitation(id, expiresAt)
            wire.send(hello)
            val reply = wire.control(PAIRING_TIMEOUT_MS)
            awaitingHello = false
            when (reply.name) {
                "accepted" -> if (reply.integer("version") != SESSION_VERSION) throw PairingException(PairingFailure.VERSION)
                "incompatibleVersion" -> throw PairingException(PairingFailure.VERSION)
                "expiredInvitation" -> throw PairingException(PairingFailure.EXPIRED)
                "rejectedInvitation" -> throw PairingException(PairingFailure.INVALID_CODE)
                else -> throw PairingException(PairingFailure.NETWORK)
            }
        } catch (error: IOException) {
            close()
            if (error is PairingException) throw error
            throw PairingException(channel.networkFailure)
        } catch (_: GeneralSecurityException) {
            close()
            throw PairingException(channel.networkFailure)
        } catch (_: SecurityException) {
            close()
            throw PairingException(channel.networkFailure)
        }
    }

    private fun checkCandidate(channel: PairingChannel, expiresAt: Instant): Boolean {
        val now = clock.instant()
        if (expiresAt > now) return false
        if (channel != PairingChannel.LAN && channel != PairingChannel.BLUETOOTH) {
            throw PairingException(PairingFailure.EXPIRED)
        }
        localJoinDeadline(expiresAt, now)
        return true
    }

    private fun verifyInvitation(id: UUID, expiresAt: Instant) {
        try {
            wire.send(Control.of("checkInvitation", "version" to JsonPrimitive(SESSION_VERSION),
                "id" to JsonPrimitive(id.toString()), "expiresAt" to JsonPrimitive(expiresAt.epochSecond)))
            val status = wire.control(PAIRING_TIMEOUT_MS)
            if (status.name == "expiredInvitation") throw PairingException(PairingFailure.EXPIRED)
            if (status.name != "invitationCurrent" || status.string("id") != id.toString() ||
                status.long("expiresAt") != expiresAt.epochSecond
            ) throw PairingException(PairingFailure.CLOCK_MISMATCH)
        } catch (error: IOException) {
            if (error is PairingException) throw error
            throw PairingException(PairingFailure.CLOCK_MISMATCH)
        }
    }

    /** Blocking. Call after the user confirms pairing. Only then give the wire to a session reader. */
    fun approve() {
        try {
            wire.send(Control.of(
                "ready", "requiresBatch" to JsonPrimitive(true),
                "commitWindow" to JsonPrimitive(MAX_COMMIT_WINDOW), "bodyWindow" to JsonPrimitive(BODY_WINDOW_BYTES),
                "bodyStream" to JsonPrimitive(true),
            ))
            val reply = wire.control(120_000)
            if (reply.name != "ready" || !reply.boolean("requiresBatch")) throw PairingException(PairingFailure.VERSION)
            commitWindow = reply.negotiatedCommitWindow()
            // Only two pull-based readers can rely exclusively on transport backpressure.
            bodyReceipts = reply.fields["bodyWindow"] == JsonPrimitive(BODY_WINDOW_BYTES) &&
                reply.fields["bodyStream"] != JsonPrimitive(true)
        } catch (error: IOException) {
            close()
            throw if (error is PairingException) error else PairingException(pairingChannel.networkFailure)
        }
    }

    override fun close() = resources.close()

    internal companion object {
        fun accepted(resources: ConnectionResources, wire: Wire, displayId: String, channel: PairingChannel): LanConnection =
            LanConnection(null, null, resources).apply {
                joining.set(true)
                this.wire = wire
                this.displayId = displayId
                this.pairingChannel = channel
            }
    }

    private class DeviceTrust(private val pin: ByteArray) : X509TrustManager {
        var mismatch = false
            private set
        var verified = false
            private set

        override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {
            val leaf = chain?.firstOrNull() ?: throw CertificateException()
            val digest = MessageDigest.getInstance("SHA-256").digest(leaf.encoded)
            if (!MessageDigest.isEqual(pin, digest)) {
                mismatch = true
                throw CertificateException()
            }
            verified = true
        }

        override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) {
            throw CertificateException()
        }

        override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
    }

}

// Socket.connect and SSLSocket.startHandshake need an explicit close to unblock on cancellation.
private suspend fun <T> cancellable(owner: ConnectionResources, block: () -> T): T =
    suspendCancellableCoroutine { continuation ->
        continuation.invokeOnCancellation {
            Dispatchers.IO.dispatch(continuation.context, Runnable { owner.close() })
        }
        Dispatchers.IO.dispatch(continuation.context, Runnable {
            if (continuation.isActive) {
                try {
                    continuation.resume(block())
                } catch (error: Exception) {
                    continuation.resumeWithException(error)
                }
            }
        })
    }

/** Legacy peers and unknown capabilities always use one v3 commit at a time. */
internal fun Control.negotiatedCommitWindow(): Int {
    val value = fields["commitWindow"] as? JsonPrimitive ?: return 1
    return if (!value.isString && value.content == MAX_COMMIT_WINDOW.toString()) MAX_COMMIT_WINDOW else 1
}

internal val PairingChannel.networkFailure: PairingFailure
    get() = when (this) {
        PairingChannel.LAN -> PairingFailure.NETWORK
        PairingChannel.TAILSCALE -> PairingFailure.TAILSCALE
        PairingChannel.RELAY -> PairingFailure.RELAY
        PairingChannel.BLUETOOTH -> PairingFailure.BLUETOOTH
    }
