package com.memolight.protocol

import java.io.Closeable
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.security.GeneralSecurityException
import java.security.MessageDigest
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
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
) : Closeable {
    constructor() : this(null, null)

    private val joining = AtomicBoolean()
    private val resources = ConnectionResources()
    internal lateinit var wire: Wire
        private set

    /** Blocking operation. The caller supplies the discovered endpoint for LAN and owns cancellation. */
    fun join(invitation: LanInvitation, lanEndpoint: InetSocketAddress? = null) {
        check(joining.compareAndSet(false, true))
        invitation.checkExpiry()
        val trust = DeviceTrust(invitation.fingerprint)
        try {
            val context = SSLContext.getInstance("TLSv1.3").apply { init(null, arrayOf(trust), null) }
            val transport = when (val route = invitation.destination) {
                Destination.Bonjour -> resources.connect(lanEndpoint ?: throw PairingException(PairingFailure.NETWORK))
                is Destination.Tailnet -> resources.connect(
                    tailnetLoopback?.let { InetSocketAddress(it, route.endpoint.port) } ?: route.endpoint,
                )
                is Destination.Relay -> RelayTunnel.open(
                    invitation, route, relayFactory ?: SSLContext.getDefault().socketFactory, resources,
                )
            }
            val made = resources.own(
                context.socketFactory.createSocket(transport, "memolight-device", transport.port, true) as SSLSocket,
            )
            made.soTimeout = PAIRING_TIMEOUT_MS
            made.enabledProtocols = arrayOf("TLSv1.3")
            made.startHandshake()
            if (!trust.verified) throw PairingException(PairingFailure.IDENTITY)
            invitation.checkExpiry()
            wire = Wire(made.inputStream, made.outputStream) { made.soTimeout = it }
            wire.send(Control.of("hello", "version" to JsonPrimitive(SESSION_VERSION), "token" to JsonPrimitive(invitation.token)))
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
            throw PairingException(invitation.channel.networkFailure)
        } catch (_: GeneralSecurityException) {
            close()
            throw PairingException(invitation.channel.networkFailure)
        }
    }

    /** Blocking. Call after the user confirms pairing. Only then give the wire to a session reader. */
    fun approve() {
        try {
            wire.send(Control.of("ready", "requiresBatch" to JsonPrimitive(true)))
            val reply = wire.control(120_000)
            if (reply.name != "ready" || !reply.boolean("requiresBatch")) throw PairingException(PairingFailure.VERSION)
        } catch (error: IOException) {
            close()
            throw if (error is PairingException) error else PairingException(PairingFailure.NETWORK)
        }
    }

    override fun close() = resources.close()

    private val PairingChannel.networkFailure: PairingFailure
        get() = when (this) {
            PairingChannel.LAN -> PairingFailure.NETWORK
            PairingChannel.TAILSCALE -> PairingFailure.TAILSCALE
            PairingChannel.RELAY -> PairingFailure.RELAY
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
