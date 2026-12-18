package com.memolight.desktop.pairing

import com.memolight.desktop.nearby.DESKTOP_GATT_PSM
import com.memolight.protocol.HostRoute
import com.memolight.protocol.HostedPairing
import com.memolight.protocol.LanConnection
import com.memolight.protocol.LanHost
import com.memolight.protocol.LanInvitation
import com.memolight.protocol.NearbyOffer
import com.memolight.protocol.NearbyStream
import com.memolight.protocol.PairingChannel
import com.memolight.protocol.PairingException
import com.memolight.protocol.PairingFailure
import com.memolight.protocol.localJoinDeadline
import com.memolight.desktop.storage.SecretProtection
import com.memolight.desktop.storage.desktopSecretProtection
import java.io.Closeable
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket
import java.nio.file.Path
import java.time.Duration
import java.time.Instant
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

private const val LAN_CONNECT_TIMEOUT_MS = 12_000L

internal class DesktopNearbyPairing(
    val connection: LanConnection,
    val verificationCode: String,
    val transport: Closeable? = null,
) : Closeable {
    override fun close() {
        closeQuietly(connection)
        transport?.let(::closeQuietly)
    }
}

/** Returns each connection before either user's approval. The caller owns results and closes them on exit. */
internal class DesktopPairing(
    private val dataDirectory: Path,
    private val protection: SecretProtection = desktopSecretProtection(dataDirectory),
    private val services: DesktopLanServices = DesktopMdns(),
    private val webAddress: () -> WebAddress = ::localWebAddress,
) {
    suspend fun hostWeb(onInvitation: (String, Instant, String) -> Unit): LanConnection {
        val route = withContext(Dispatchers.IO) {
            val address = webAddress()
            HostRoute.Lan(address.ip, DesktopWeb(address))
        }
        return hostInvitation(
            route,
            nearby = false,
            publish = {
                onInvitation(checkNotNull(it.invitationCode), it.expiresAt, it.displayId)
                null
            },
            finish = { accepted, _ -> accepted.connection },
        )
    }

    suspend fun host(route: HostRoute, onInvitation: (String, Instant, String?) -> Unit): LanConnection {
        require(route != HostRoute.Bluetooth)
        return hostInvitation(
            route,
            nearby = false,
            publish = {
                val code = checkNotNull(it.invitationCode)
                val port = it.localPort
                val alternate = if (route is HostRoute.Lan && route.web == null && port >= 32768) {
                    withContext(Dispatchers.IO) {
                        // Failure to find a private address must not disable the native invitation.
                        val address = route.bindAddress ?: runCatching { webAddress().ip }.getOrNull()
                        if (address is java.net.Inet4Address && address.isSiteLocalAddress) {
                            "memolight-wx:1:${address.hostAddress}:$port:$code"
                        } else null
                    }
                } else null
                onInvitation(code, it.expiresAt, alternate)
                null
            },
            finish = { accepted, _ -> accepted.connection },
        )
    }

    suspend fun hostNearby(
        publish: suspend (ByteArray, Instant) -> Closeable,
        onWaiting: (Instant) -> Unit,
    ): DesktopNearbyPairing = hostInvitation(
        HostRoute.Lan(),
        nearby = true,
        publish = { host ->
            val service = publish(host.nearbyPayload(), host.expiresAt)
            try {
                onWaiting(host.expiresAt)
            } catch (error: Exception) {
                closeOutsideUi(service)
                throw error
            }
            service
        },
        finish = { accepted, _ -> nearbyPairing(accepted) },
    )

    suspend fun hostBluetooth(
        publish: suspend (ByteArray, Instant, () -> Socket) -> Closeable,
        onWaiting: (Instant) -> Unit,
    ): DesktopNearbyPairing = hostInvitation(
        HostRoute.Bluetooth,
        nearby = true,
        publish = { host ->
            val service = publish(host.nearbyPayload(DESKTOP_GATT_PSM), host.expiresAt, host::openBluetoothBridge)
            try {
                onWaiting(host.expiresAt)
            } catch (error: Exception) {
                closeOutsideUi(service)
                throw error
            }
            service
        },
        finish = { accepted, transport -> nearbyPairing(accepted, transport) },
    )

    suspend fun join(code: String): LanConnection {
        val invitation = LanInvitation.parseForJoin(code)
        if (invitation.channel != PairingChannel.LAN) {
            return connect { it.join(invitation); it }
        }
        return LanConnection().also { it.joinLocal(invitation, ::localLanLink, services::resolve) }
    }

    suspend fun joinNearby(offer: NearbyOffer): DesktopNearbyPairing {
        if (offer.psm != 0) throw PairingException(PairingFailure.BLUETOOTH)
        val endpoints = services.resolve(offer.serviceName, localJoinDeadline(offer.expiresAt))
        return tryAddresses(endpoints) { endpoint ->
            connect { DesktopNearbyPairing(it, it.joinNearby(offer, endpoint)) }
        }
    }

    suspend fun joinBluetooth(offer: NearbyOffer, openStream: () -> NearbyStream): DesktopNearbyPairing {
        if (offer.psm != DESKTOP_GATT_PSM) throw PairingException(PairingFailure.BLUETOOTH)
        return connect { DesktopNearbyPairing(it, it.joinNearby(offer, openStream = openStream)) }
    }

    suspend fun approve(connection: LanConnection) {
        pairingCall(onCancel = connection::close, block = connection::approve)
    }

    private suspend fun <T> hostInvitation(
        requestedRoute: HostRoute,
        nearby: Boolean,
        publish: suspend (LanHost) -> Closeable?,
        finish: (HostedPairing, Closeable?) -> T,
    ): T {
        val route = when (requestedRoute) {
            is HostRoute.Tailnet -> HostRoute.Tailnet(resolveTailnetAddress(requestedRoute.address))
            is HostRoute.Lan -> if (!nearby && requestedRoute.web == null && requestedRoute.bindAddress == null) {
                HostRoute.Lan(link = withContext(Dispatchers.IO) { localLanLink() })
            } else requestedRoute
            else -> requestedRoute
        }
        val identity = withContext(Dispatchers.IO) { DesktopIdentity.load(dataDirectory, protection) }
        val host = LanHost(identity.context, identity.fingerprint, route, nearby)
        var lan: Closeable? = null
        var publication: Closeable? = null
        var accepted: HostedPairing? = null
        var transferred = false
        try {
            pairingCall(onCancel = host::close, block = host::start)
            val remaining = Duration.between(Instant.now(), host.expiresAt).toMillis()
            if (withTimeoutOrNull(remaining) {
                if (route is HostRoute.Lan && route.web == null) {
                    lan = services.publish(host.serviceName, host.localPort, route.bindAddress)
                }
                publication = publish(host)
                true
            } != true) throw PairingException(PairingFailure.EXPIRED)
            val pair = pairingCall(onCancel = host::close, onLostResult = { closeQuietly(it.connection) }, block = host::accept)
            accepted = pair
            val ownsTransport = route == HostRoute.Bluetooth
            withContext(NonCancellable + Dispatchers.IO) {
                lan?.let(::closeQuietly)
                lan = null
                if (!ownsTransport) {
                    publication?.let(::closeQuietly)
                    publication = null
                }
            }
            currentCoroutineContext().ensureActive()
            return finish(pair, publication).also { transferred = true }
        } finally {
            if (!transferred) {
                withContext(NonCancellable + Dispatchers.IO) {
                    closeQuietly(host)
                    accepted?.connection?.let(::closeQuietly)
                    lan?.let(::closeQuietly)
                    publication?.let(::closeQuietly)
                }
            }
        }
    }

    private suspend fun <T> connect(open: (LanConnection) -> T): T {
        val connection = LanConnection()
        return try {
            pairingCall(onCancel = connection::close, onLostResult = { connection.close() }) { open(connection) }
        } catch (error: Exception) {
            closeOutsideUi(connection)
            throw error
        }
    }

    private suspend fun <T : Closeable> tryAddresses(
        endpoints: List<InetSocketAddress>,
        action: suspend (InetSocketAddress) -> T,
    ): T {
        var acquired: T? = null
        try {
            return withTimeoutOrNull(LAN_CONNECT_TIMEOUT_MS) {
                for (endpoint in endpoints) {
                    try {
                        return@withTimeoutOrNull action(endpoint).also { acquired = it }
                    } catch (error: PairingException) {
                        if (error.failure != PairingFailure.NETWORK) throw error
                    }
                }
                null
            } ?: throw PairingException(PairingFailure.NETWORK)
        } catch (error: Exception) {
            acquired?.let { closeOutsideUi(it) }
            throw error
        }
    }

    private fun nearbyPairing(pair: HostedPairing, transport: Closeable? = null): DesktopNearbyPairing =
        DesktopNearbyPairing(pair.connection, checkNotNull(pair.verificationCode), transport)
}

// Cancellation must close the host or socket while another worker is blocked in accept, TLS or DNS.
internal suspend fun <T> pairingCall(
    onCancel: () -> Unit,
    onLostResult: (T) -> Unit = {},
    block: () -> T,
): T = suspendCancellableCoroutine { continuation ->
    fun release(action: () -> Unit) {
        Dispatchers.IO.dispatch(continuation.context, Runnable { closeQuietly(Closeable(action)) })
    }
    continuation.invokeOnCancellation { release(onCancel) }
    Dispatchers.IO.dispatch(continuation.context, Runnable {
        if (!continuation.isActive) return@Runnable
        try {
            continuation.resume(block()) { _, value, _ -> release { onLostResult(value) } }
        } catch (error: Throwable) {
            continuation.resumeWithException(error)
        }
    })
}

internal suspend fun closeOutsideUi(resource: Closeable) {
    withContext(NonCancellable + Dispatchers.IO) { closeQuietly(resource) }
}

internal fun closeQuietly(resource: Closeable) {
    try {
        resource.close()
    } catch (_: IOException) {
        // Closing another resource must not be skipped.
    } catch (_: RuntimeException) {
        // The platform may already have released its handle.
    }
}

private val tailnetName = Regex("[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*")

internal suspend fun resolveTailnetAddress(raw: String): String = withContext(Dispatchers.IO) {
    val address = raw.trim()
    val host = address.removeSuffix(".")
    if (!host.endsWith(".ts.net", ignoreCase = true)) return@withContext address
    if (host.length > 253 || !tailnetName.matches(host)) throw PairingException(PairingFailure.INVALID_CODE)
    try {
        InetAddress.getAllByName(host).firstOrNull { isTailnetAddress(it) && NetworkInterface.getByInetAddress(it) != null }
            ?.let { InetAddress.getByAddress(it.address).hostAddress }
            ?: throw PairingException(PairingFailure.TAILSCALE)
    } catch (_: IOException) {
        throw PairingException(PairingFailure.TAILSCALE)
    } catch (_: SecurityException) {
        throw PairingException(PairingFailure.TAILSCALE)
    }
}

private val tailnetV6Prefix = byteArrayOf(0xfd.toByte(), 0x7a, 0x11, 0x5c, 0xa1.toByte(), 0xe0.toByte())

internal fun isTailnetAddress(address: InetAddress): Boolean {
    val bytes = address.address
    return when (bytes.size) {
        4 -> bytes[0] == 100.toByte() && bytes[1] in 64..127
        16 -> tailnetV6Prefix.indices.all { bytes[it] == tailnetV6Prefix[it] }
        else -> false
    }
}
