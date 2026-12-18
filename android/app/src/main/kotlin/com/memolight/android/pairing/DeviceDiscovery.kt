package com.memolight.android.pairing

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import com.memolight.protocol.LanConnection
import com.memolight.protocol.LanInvitation
import com.memolight.protocol.LanLink
import com.memolight.protocol.NearbyOffer
import com.memolight.protocol.PairingException
import com.memolight.protocol.PairingFailure
import com.memolight.protocol.localJoinDeadline
import java.net.InetSocketAddress
import java.time.Duration
import java.time.Instant
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withTimeoutOrNull

internal fun Context.currentLanLink(): LanLink? {
    try {
        val service = getSystemService(ConnectivityManager::class.java) ?: return null
        val network = service.activeNetwork ?: return null
        val capabilities = service.getNetworkCapabilities(network) ?: return null
        if (!capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) ||
            capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN) ||
            !capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
            !capabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
        ) return null
        return service.getLinkProperties(network)?.linkAddresses?.firstNotNullOfOrNull {
            LanLink.from(it.address, it.prefixLength)
        }
    } catch (_: SecurityException) {
        // Missing network details only disable the optional hint.
        return null
    }
}

internal class DeviceDiscovery(private val context: Context) {
    private val manager = context.getSystemService(NsdManager::class.java)

    suspend fun join(connection: LanConnection, invitation: LanInvitation) =
        connection.joinLocal(invitation, context::currentLanLink) { name, deadline -> listOf(find(name, deadline)) }

    suspend fun find(offer: NearbyOffer): InetSocketAddress = find(offer.serviceName, localJoinDeadline(offer.expiresAt))

    private suspend fun find(serviceName: String, deadline: Instant): InetSocketAddress {
        val budget = Duration.between(Instant.now(), deadline).toMillis().coerceAtMost(15_000)
        val service = manager ?: throw PairingException(PairingFailure.NETWORK)
        return withTimeoutOrNull(budget) { discover(service, serviceName) }
            ?: throw PairingException(PairingFailure.NETWORK)
    }

    private suspend fun discover(manager: NsdManager, serviceName: String): InetSocketAddress? {
        val announced = CompletableDeferred<NsdServiceInfo?>()
        val finished = AtomicBoolean()
        val listener = object : NsdManager.DiscoveryListener {
            fun stop() {
                finished.set(true)
                try { manager.stopServiceDiscovery(this) }
                catch (_: IllegalArgumentException) { /* Discovery has already stopped. */ }
                catch (_: SecurityException) { /* The permission may have been revoked. */ }
            }

            override fun onDiscoveryStarted(type: String) {
                if (finished.get()) stop()
            }
            override fun onStartDiscoveryFailed(type: String, code: Int) { announced.complete(null) }
            override fun onStopDiscoveryFailed(type: String, code: Int) = Unit
            override fun onServiceLost(info: NsdServiceInfo) = Unit
            override fun onDiscoveryStopped(type: String) { announced.complete(null) }

            override fun onServiceFound(info: NsdServiceInfo) {
                if (serviceName.equals(info.serviceName, ignoreCase = true)) announced.complete(info)
            }
        }
        val target = NsdServiceInfo().apply {
            this.serviceName = serviceName
            serviceType = LanInvitation.SERVICE_TYPE
        }
        try {
            try {
                manager.discoverServices(LanInvitation.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener)
            } catch (_: IllegalArgumentException) {
                announced.complete(null)
            }
            return resolveLanEndpoint(announced, target) { resolve(manager, it, serviceName) }
        } catch (_: SecurityException) {
            throw PairingException(PairingFailure.NETWORK)
        } finally {
            listener.stop()
        }
    }

    // API 29 has no way to cancel a started resolveService. Each result is scoped to this lookup.
    @Suppress("DEPRECATION")
    private suspend fun resolve(manager: NsdManager, target: NsdServiceInfo, name: String): InetSocketAddress? {
        val result = CompletableDeferred<InetSocketAddress?>()
        try {
            manager.resolveService(target, object : NsdManager.ResolveListener {
                override fun onResolveFailed(info: NsdServiceInfo, code: Int) { result.complete(null) }

                override fun onServiceResolved(info: NsdServiceInfo) {
                    val address = info.host
                    val valid = name.equals(info.serviceName, ignoreCase = true) && address != null && info.port in 1..65535
                    result.complete(if (valid) InetSocketAddress(address, info.port) else null)
                }
            })
        } catch (_: IllegalArgumentException) {
            return null
        }
        return result.await()
    }
}

// A named lookup works when browsing misses an existing announcement. Keep one resolver in flight.
internal suspend fun <T : Any> resolveLanEndpoint(
    announced: Deferred<T?>,
    target: T,
    resolve: suspend (T) -> InetSocketAddress?,
): InetSocketAddress? {
    var service = withTimeoutOrNull(350) { announced.await() }
    repeat(2) { attempt ->
        currentCoroutineContext().ensureActive()
        resolve(service ?: target)?.let { return it }
        if (attempt == 0) {
            delay(500)
            if (announced.isCompleted) service = announced.await()
        }
    }
    return if (service == null) announced.await()?.let { resolve(it) } else null
}
