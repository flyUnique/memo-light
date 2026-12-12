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
import java.util.Base64
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLException
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory
import javax.net.ssl.X509TrustManager
import kotlinx.serialization.json.JsonPrimitive

/** Joins exactly one invitation. [close] is safe from another thread and releases blocked I/O. */
class LanConnection internal constructor(
    private val relayFactory: SSLSocketFactory?,
    private val tailnetLoopback: InetAddress?,
    private val resources: ConnectionResources = ConnectionResources(),
) : Closeable {
    constructor() : this(null, null)

    /** Available once the invitation has been accepted. This public hint is not proof of identity. */
    lateinit var displayId: String
        private set
    internal var commitWindow = 1
        private set
    private var pairingChannel: PairingChannel = PairingChannel.LAN
    private val joining = AtomicBoolean()
    internal lateinit var wire: Wire
        private set

    /** Blocking operation. The caller supplies the discovered endpoint for LAN and owns cancellation. */
    fun join(invitation: LanInvitation, lanEndpoint: InetSocketAddress? = null) {
        joinDevice(
            invitation.channel, invitation.fingerprint, { invitation.checkExpiry() },
            Control.of("hello", "version" to JsonPrimitive(SESSION_VERSION), "token" to JsonPrimitive(invitation.token)),
        ) {
            when (val route = invitation.destination) {
                Destination.Bonjour -> resources.connect(lanEndpoint ?: throw PairingException(PairingFailure.NETWORK))
                is Destination.Tailnet -> resources.connect(
                    tailnetLoopback?.let { InetSocketAddress(it, route.endpoint.port) } ?: route.endpoint,
                )
                is Destination.Relay -> RelayTunnel.open(
                    invitation, route, relayFactory ?: SSLContext.getDefault().socketFactory, resources,
                )
            }
        }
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
            offer.channel, offer.fingerprint, { offer.checkExpiry() },
            Control.of(
                "nearbyHello", "version" to JsonPrimitive(SESSION_VERSION),
                "nonce" to JsonPrimitive(Base64.getEncoder().encodeToString(nonce)),
            ),
        ) {
            if (offer.psm == 0) {
                resources.connect(lanEndpoint ?: throw PairingException(PairingFailure.NETWORK))
            } else {
                val transport = resources.own(openStream?.invoke() ?: throw PairingException(PairingFailure.BLUETOOTH))
                transport.connect()
                resources.bridge(transport.inputStream, transport.outputStream, transport.writeSize)
            }
        }
        displayId = offer.displayId
        return offer.verificationCode(nonce)
    }

    private fun joinDevice(
        channel: PairingChannel,
        fingerprint: ByteArray,
        checkExpiry: () -> Unit,
        hello: Control,
        connect: () -> Socket,
    ) {
        check(joining.compareAndSet(false, true))
        pairingChannel = channel
        val trust = DeviceTrust(fingerprint)
        try {
            checkExpiry()
            val context = SSLContext.getInstance("TLSv1.3").apply { init(null, arrayOf(trust), null) }
            val transport = connect()
            val made = resources.own(
                context.socketFactory.createSocket(transport, "memolight-device", transport.port, true) as SSLSocket,
            )
            made.soTimeout = PAIRING_TIMEOUT_MS
            made.enabledProtocols = arrayOf("TLSv1.3")
            made.startHandshake()
            if (!trust.verified) throw PairingException(PairingFailure.IDENTITY)
            checkExpiry()
            wire = Wire(made.inputStream, made.outputStream) { made.soTimeout = it }
            wire.send(hello)
            val reply = wire.control(PAIRING_TIMEOUT_MS)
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
            if (trust.mismatch && error is SSLException) throw PairingException(PairingFailure.IDENTITY)
            throw PairingException(channel.networkFailure)
        } catch (_: GeneralSecurityException) {
            close()
            throw PairingException(channel.networkFailure)
        } catch (_: SecurityException) {
            close()
            throw PairingException(channel.networkFailure)
        }
    }

    /** Blocking. Call after the user confirms pairing. Only then give the wire to a session reader. */
    fun approve() {
        try {
            wire.send(Control.of("ready", "requiresBatch" to JsonPrimitive(true), "commitWindow" to JsonPrimitive(MAX_COMMIT_WINDOW)))
            val reply = wire.control(120_000)
            if (reply.name != "ready" || !reply.boolean("requiresBatch")) throw PairingException(PairingFailure.VERSION)
            commitWindow = reply.negotiatedCommitWindow()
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
