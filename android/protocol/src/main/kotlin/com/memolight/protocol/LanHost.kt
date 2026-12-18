package com.memolight.protocol

import java.io.Closeable
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.security.GeneralSecurityException
import java.security.MessageDigest
import java.security.SecureRandom
import java.time.Duration
import java.time.Instant
import java.util.Base64
import java.util.UUID
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLSocketFactory
import kotlinx.serialization.json.JsonPrimitive

/** Selects the only transport available for a hosted invitation. */
sealed interface HostRoute {
    /** A web invitation binds an explicit LAN address instead of publishing a native pairing service. */
    class Lan(
        val bindAddress: InetAddress? = null,
        val web: WebUpgrade? = null,
        val link: LanLink? = null,
    ) : HostRoute {
        init {
            require(web == null || bindAddress is Inet4Address &&
                (bindAddress.isSiteLocalAddress || bindAddress.isLoopbackAddress))
        }
    }

    /** Allow fallback to IPv4 loopback when the platform's trusted VPN forwards incoming traffic there. */
    class Tailnet(val address: String, val trustedLoopbackForwarding: Boolean = false) : HostRoute

    class Relay(val host: String, val port: Int, val accessKey: String) : HostRoute

    /** The app forwards an accepted Bluetooth stream through [LanHost.openBluetoothBridge]. */
    data object Bluetooth : HostRoute
}

/** Runs inside device TLS on the host I/O thread. Return null after serving a page or throw IOException
 * to reject a request. A successful upgrade yields v3 streams. The host retains ownership of the socket. */
fun interface WebUpgrade {
    fun handle(socket: SSLSocket): Pair<InputStream, OutputStream>?
}

/** The caller owns the accepted connection and requests user approval. Show the code for nearby pairings. */
class HostedPairing internal constructor(val connection: LanConnection, val verificationCode: String?)

/** Owns one temporary invitation. Call [start] and [accept] off the UI thread and [close] to cancel pending I/O. */
class LanHost internal constructor(
    private val context: SSLContext,
    fingerprint: ByteArray,
    private val route: HostRoute,
    nearby: Boolean,
    private val relayFactory: SSLSocketFactory?,
    lifetimeSeconds: Long,
) : Closeable {
    /** The server context must hold the private key matching the given SHA-256 leaf certificate fingerprint. */
    constructor(context: SSLContext, fingerprint: ByteArray, route: HostRoute, nearby: Boolean = false) :
        this(context, fingerprint, route, nearby, null, 120)

    private val pin = fingerprint.copyOf().also { require(it.size == 32) }
    private val random = SecureRandom()
    private val token = randomKey()
    private var id = UUID.randomUUID()
    private val nearbyOnly = nearby || route == HostRoute.Bluetooth
    private val web = (route as? HostRoute.Lan)?.web
    private val nearbyOffer: NearbyOffer
        get() = NearbyOffer(id, pin, expiresAt, 0)
    private val channel = when (route) {
        is HostRoute.Lan -> PairingChannel.LAN
        is HostRoute.Tailnet -> PairingChannel.TAILSCALE
        is HostRoute.Relay -> PairingChannel.RELAY
        HostRoute.Bluetooth -> PairingChannel.BLUETOOTH
    }

    private val lock = Any()
    private val listenerResources = ConnectionResources()
    private val deadlines = ScheduledThreadPoolExecutor(1) { task ->
        Thread(task, "Memolight invitation deadline").apply { isDaemon = true }
    }.apply { removeOnCancelPolicy = true }
    private var started = false
    private var accepting = false
    private var closed = false
    private var candidate: ConnectionResources? = null
    private var bluetoothBridge: Socket? = null
    private var listener: ServerSocket? = null
    private var relay: SSLSocket? = null

    @Volatile
    private var invitation: LanInvitation? = null

    /** The port assigned by [start]. Relay invitations have no public local port. */
    val localPort: Int get() = listener?.localPort ?: 0
    val serviceName: String get() = "Memolight-$id"
    val displayId: String get() = nearbyOffer.displayId
    val expiresAt: Instant = Instant.ofEpochSecond(Instant.now().plusSeconds(lifetimeSeconds).epochSecond)

    /** Read after [start]. Web links carry credentials only in the fragment. Never log either format. */
    val invitationCode: String? get() {
        val issued = invitation?.takeUnless { nearbyOnly } ?: return null
        if (web == null) return issued.encoded()
        val host = checkNotNull(listener).inetAddress.hostAddress
        val secret = Base64.getUrlEncoder().withoutPadding().encodeToString(token)
        val fingerprint = pin.joinToString("") { (it.toInt() and 255).toString(16).padStart(2, '0') }
        return "https://$host:$localPort/#$id.$secret.$fingerprint"
    }

    init {
        require(!nearby || (route is HostRoute.Lan && web == null) || route == HostRoute.Bluetooth)
    }

    /** Publish after [start]. Only Bluetooth invitations accept a nonzero L2CAP PSM. */
    fun nearbyPayload(psm: Int = 0): ByteArray {
        check(nearbyOnly && invitation != null)
        require(if (route == HostRoute.Bluetooth) psm in 1..255 else psm == 0)
        return NearbyOffer(id, pin, expiresAt, psm).encoded()
    }

    /** Binds the selected address or registers the remote room, then makes the invitation available to publish. */
    fun start() {
        synchronized(lock) {
            check(!started)
            ensureOpen()
            started = true
            val expiryDelay = Duration.between(Instant.now(), expiresAt).toMillis().coerceAtLeast(0) + 1
            deadlines.schedule({ close() }, expiryDelay, TimeUnit.MILLISECONDS)
        }
        try {
            val destination = when (val selected = route) {
                is HostRoute.Lan -> {
                    listener = listen(selected.bindAddress)
                    val link = selected.link
                    if (!nearbyOnly && web == null && link != null &&
                        (selected.bindAddress == null || selected.bindAddress == link.address)
                    ) id = link.serviceId(id, localPort)
                    Destination.Bonjour
                }
                is HostRoute.Tailnet -> {
                    val address = LanInvitation.tailnetAddress(selected.address)
                    val bound = try {
                        listen(address)
                    } catch (error: IOException) {
                        if (!selected.trustedLoopbackForwarding) throw error
                        listen(IPV4_LOOPBACK)
                    }
                    listener = bound
                    Destination.Tailnet(InetSocketAddress(address, bound.localPort))
                }
                is HostRoute.Relay -> {
                    val room = LanInvitation.relayDestination(selected.host, selected.port, randomKey())
                    val owner = newCandidate()
                    relay = RelayTunnel.host(id, room, selected.accessKey, relayFactory ?: SSLContext.getDefault().socketFactory, owner)
                    room
                }
                HostRoute.Bluetooth -> {
                    listener = listen(IPV4_LOOPBACK)
                    Destination.Bonjour
                }
            }
            synchronized(lock) {
                ensureOpen()
                invitation = LanInvitation(id, Base64.getEncoder().encodeToString(token), pin, expiresAt, destination)
            }
        } catch (_: IOException) {
            close()
            throw failure()
        } catch (_: GeneralSecurityException) {
            close()
            throw failure()
        } catch (_: SecurityException) {
            close()
            throw failure()
        }
    }

    /** Opens the loopback side of one accepted Bluetooth stream. The caller forwards ciphertext and closes the socket on EOF. */
    fun openBluetoothBridge(): Socket {
        check(route == HostRoute.Bluetooth)
        val socket = Socket(Proxy.NO_PROXY)
        try {
            socket.bind(InetSocketAddress(IPV4_LOOPBACK, 0))
            val target = synchronized(lock) {
                ensureOpen()
                check(invitation != null)
                if (bluetoothBridge?.isClosed == false) throw failure()
                // Reserve this exact source address before the listener can see the connection.
                bluetoothBridge = socket
                InetSocketAddress(IPV4_LOOPBACK, localPort)
            }
            socket.connect(target, PAIRING_TIMEOUT_MS)
            return socket
        } catch (error: Exception) {
            socket.close()
            throw error
        }
    }

    /** Accepts one authenticated peer, then stops listening and transfers connection ownership to the caller. */
    fun accept(): HostedPairing {
        synchronized(lock) {
            check(invitation != null && !accepting)
            ensureOpen()
            accepting = true
        }
        try {
            while (true) {
                val room = relay
                val owner = if (room == null) newCandidate() else synchronized(lock) {
                    ensureOpen()
                    checkNotNull(candidate)
                }
                val transport = if (room == null) owner.own(checkNotNull(listener).accept())
                else RelayTunnel.accept(room, owner)
                val bridge = if (route == HostRoute.Bluetooth) {
                    synchronized(lock) {
                        ensureOpen()
                        bluetoothBridge?.takeIf { !it.isClosed && it.localSocketAddress == transport.remoteSocketAddress }
                            ?.let(owner::own)
                    }
                } else null
                if (route == HostRoute.Bluetooth && bridge == null) {
                    owner.close()
                    continue
                }
                val timeLimit = AtomicBoolean()
                val timeout = synchronized(lock) {
                    ensureOpen()
                    deadlines.schedule({
                        if (timeLimit.compareAndSet(false, true)) owner.close()
                    }, 5, TimeUnit.SECONDS)
                }
                var authenticated = false
                try {
                    val wire = serverWire(transport, owner)
                    if (wire == null) {
                        owner.close()
                        continue
                    }
                    val verification = authenticate(wire)
                    authenticated = true
                    wire.send(Control.of("accepted", "version" to JsonPrimitive(SESSION_VERSION)))
                    if (!timeLimit.compareAndSet(false, true)) throw SocketTimeoutException()
                    synchronized(lock) {
                        ensureOpen()
                        candidate = null
                        if (bluetoothBridge === bridge) bluetoothBridge = null
                    }
                    return HostedPairing(LanConnection.accepted(owner, wire, displayId, channel), verification)
                } catch (error: IOException) {
                    owner.close()
                    if (room != null || authenticated) throw error
                } finally {
                    timeLimit.set(true)
                    timeout.cancel(false)
                }
            }
        } catch (error: IOException) {
            if (error is PairingException) throw error
            throw failure()
        } finally {
            close()
        }
    }

    override fun close() {
        val (owner, bridge) = synchronized(lock) {
            if (closed) return
            closed = true
            (candidate to bluetoothBridge).also {
                candidate = null
                bluetoothBridge = null
            }
        }
        deadlines.shutdownNow()
        listenerResources.close()
        owner?.close()
        try { bridge?.close() } catch (_: IOException) { /* The closing host also owns any pending candidate. */ }
    }

    private fun listen(address: InetAddress?): ServerSocket {
        val socket = listenerResources.own(ServerSocket())
        try {
            socket.bind(InetSocketAddress(address, 0), 8)
            return socket
        } catch (error: IOException) {
            socket.close()
            throw error
        }
    }

    private fun newCandidate(): ConnectionResources = synchronized(lock) {
        ensureOpen()
        ConnectionResources().also { candidate = it }
    }

    private fun serverWire(transport: Socket, owner: ConnectionResources): Wire? {
        transport.tcpNoDelay = true
        val socket = owner.own(context.socketFactory.createSocket(transport, "memolight-device", transport.port, true) as SSLSocket)
        socket.useClientMode = false
        socket.enabledProtocols = arrayOf("TLSv1.3")
        socket.soTimeout = PAIRING_TIMEOUT_MS
        socket.startHandshake()
        if (web != null) {
            val (input, output) = web.handle(socket) ?: return null
            return Wire(input, output) { socket.soTimeout = it }
        }
        return Wire(socket.inputStream, socket.outputStream) { socket.soTimeout = it }
    }

    private fun authenticate(wire: Wire): String? {
        val first = wire.control(PAIRING_TIMEOUT_MS)
        val hello = if (first.name == "checkInvitation") {
            // Keep the same candidate deadline. Verification neither reserves nor consumes the invitation.
            synchronized(lock) { ensureOpen() }
            if (web != null || route !is HostRoute.Lan && route != HostRoute.Bluetooth ||
                first.integer("version") != SESSION_VERSION || first.string("id") != id.toString() ||
                first.long("expiresAt") != expiresAt.epochSecond
            ) {
                wire.send(Control.of("expiredInvitation"))
                throw PairingException(PairingFailure.EXPIRED)
            }
            wire.send(Control.of("invitationCurrent", "id" to JsonPrimitive(id.toString()),
                "expiresAt" to JsonPrimitive(expiresAt.epochSecond)))
            wire.control(PAIRING_TIMEOUT_MS)
        } else first
        val verification = when {
            hello.name == "nearbyHello" && nearbyOnly -> {
                val nonce = pairingKey(wire, hello.string("nonce"))
                nearbyOffer.verificationCode(nonce)
            }
            hello.name == "hello" && !nearbyOnly -> {
                if (!MessageDigest.isEqual(token, pairingKey(wire, hello.string("token")))) reject(wire)
                null
            }
            else -> reject(wire)
        }
        if (hello.integer("version") != SESSION_VERSION) {
            wire.send(Control.of("incompatibleVersion"))
            throw PairingException(PairingFailure.VERSION)
        }
        if (Instant.now() >= expiresAt) {
            wire.send(Control.of("expiredInvitation"))
            throw PairingException(PairingFailure.EXPIRED)
        }
        return verification
    }

    private fun pairingKey(wire: Wire, encoded: String): ByteArray =
        try { decodePairingKey(encoded) } catch (_: PairingException) { reject(wire) }

    private fun reject(wire: Wire): Nothing {
        wire.send(Control.of("rejectedInvitation"))
        throw PairingException(PairingFailure.INVALID_CODE)
    }

    private fun ensureOpen() {
        if (closed || Instant.now() >= expiresAt) throw failure()
    }

    private fun failure(): PairingException = PairingException(
        if (Instant.now() >= expiresAt) PairingFailure.EXPIRED else channel.networkFailure,
    )

    private fun randomKey(): ByteArray = ByteArray(32).also(random::nextBytes)
}
