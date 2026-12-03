package com.memolight.desktop.pairing

import com.memolight.protocol.LanInvitation
import com.memolight.protocol.PairingException
import com.memolight.protocol.PairingFailure
import java.io.Closeable
import java.io.IOException
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.time.Duration
import java.time.Instant
import java.util.UUID
import java.util.concurrent.CompletableFuture
import javax.jmdns.JmDNS
import javax.jmdns.ServiceEvent
import javax.jmdns.ServiceInfo
import javax.jmdns.ServiceListener
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

private const val RESOLUTION_TIMEOUT_MS = 8_000L
private const val ADDITIONAL_RESULTS_MS = 250L
private val serviceType = "${LanInvitation.SERVICE_TYPE}.local."

/** The desktop platform owns publication until its temporary listener accepts a connection or is closed. */
internal interface DesktopLanServices {
    suspend fun publish(name: String, port: Int, bindAddress: InetAddress?): Closeable
    suspend fun resolve(name: String, expiresAt: Instant): List<InetSocketAddress>
}

internal class DesktopMdns(
    private val interfaceAddresses: () -> List<InetAddress> = ::eligibleAddresses,
) : DesktopLanServices {
    override suspend fun publish(name: String, port: Int, bindAddress: InetAddress?): Closeable {
        val resources = DnsResources()
        try {
            return pairingCall(onCancel = resources::close, onLostResult = Closeable::close) {
                val addresses = bindAddress?.let(::listOf) ?: interfaceAddresses()
                var registered = false
                for ((index, address) in addresses.withIndex()) {
                    val dns = try { resources.open(address, "${name.lowercase()}-$index") } catch (_: IOException) {
                        continue
                    }
                    try {
                        // JmDNS binds a ServiceInfo to one interface. The TXT record contains no credentials.
                        val service = ServiceInfo.create(serviceType, name, port, "")
                        dns.registerService(service)
                        if (service.name == name) registered = true
                        else resources.remove(dns)
                    } catch (_: IOException) {
                        resources.remove(dns)
                    }
                }
                if (!registered) throw PairingException(PairingFailure.NETWORK)
                resources
            }
        } catch (error: Exception) {
            closeOutsideUi(resources)
            throw error
        }
    }

    override suspend fun resolve(name: String, expiresAt: Instant): List<InetSocketAddress> = coroutineScope {
        val budget = Duration.between(Instant.now(), expiresAt).toMillis().coerceAtMost(RESOLUTION_TIMEOUT_MS)
        if (budget <= 0) throw PairingException(PairingFailure.EXPIRED)
        val addresses = withContext(Dispatchers.IO) { interfaceAddresses() }
        if (addresses.isEmpty()) throw PairingException(PairingFailure.NETWORK)
        val responses = Channel<List<InetSocketAddress>>(addresses.size)
        val workers = addresses.map { address ->
            launch { responses.send(resolveOnInterface(name, address, budget)) }
        }
        try {
            val endpoints = mutableListOf<InetSocketAddress>()
            var remaining = workers.size
            while (remaining > 0 && endpoints.isEmpty()) {
                endpoints += responses.receive()
                remaining--
            }
            if (endpoints.isEmpty()) {
                throw PairingException(if (Instant.now() >= expiresAt) PairingFailure.EXPIRED else PairingFailure.NETWORK)
            }
            withTimeoutOrNull(ADDITIONAL_RESULTS_MS) {
                repeat(remaining) { endpoints += responses.receive() }
            }
            endpoints.distinctBy { it.address.hostAddress to it.port }.sortedBy { it.address !is Inet4Address }
        } finally {
            workers.forEach { it.cancel() }
            responses.cancel()
        }
    }

    private suspend fun resolveOnInterface(name: String, address: InetAddress, budget: Long): List<InetSocketAddress> {
        val resources = DnsResources()
        val result = CompletableDeferred<List<InetSocketAddress>>()
        return try {
            pairingCall(onCancel = resources::close) {
                val dns = resources.open(address, "memolight-discovery-${UUID.randomUUID()}")
                // Address and service records can arrive in separate packets during publication.
                dns.addServiceListener(serviceType, object : ServiceListener {
                    override fun serviceAdded(event: ServiceEvent) = Unit
                    override fun serviceRemoved(event: ServiceEvent) = Unit

                    override fun serviceResolved(event: ServiceEvent) {
                        val found = event.info
                        if (!event.name.equals(name, ignoreCase = true) || found.port !in 1..65535) return
                        val endpoints = try {
                            found.inetAddresses.mapNotNull { peer ->
                                scopedAddress(peer, address)?.let { InetSocketAddress(it, found.port) }
                            }
                        } catch (_: IOException) {
                            return
                        }
                        if (endpoints.isNotEmpty()) result.complete(endpoints)
                    }
                })
                dns.requestServiceInfo(serviceType, name, true)
            }
            withTimeoutOrNull(budget) { result.await() }.orEmpty()
        } catch (_: IOException) {
            emptyList()
        } finally {
            closeOutsideUi(resources)
        }
    }

    private fun scopedAddress(peer: InetAddress, bound: InetAddress): InetAddress? {
        if (peer.isAnyLocalAddress || peer.isMulticastAddress) return null
        if (peer is Inet6Address && peer.isLinkLocalAddress && peer.scopeId == 0) {
            val network = NetworkInterface.getByInetAddress(bound) ?: return null
            return try { Inet6Address.getByAddress(null, peer.address, network) } catch (_: IOException) { null }
        }
        return peer
    }

    private class DnsResources : Closeable {
        private var closed = false
        private val members = mutableListOf<JmDNS>()

        fun open(address: InetAddress, host: String): JmDNS {
            synchronized(this) { if (closed) throw IOException("Discovery closed") }
            // JmDNS asks the address for its hostname even if one is supplied. Use the local
            // label so link-local IPv6 adapters do not wait for an unrelated reverse DNS lookup.
            val namedAddress = if (address is Inet6Address) {
                Inet6Address.getByAddress(host, address.address, address.scopeId)
            } else {
                InetAddress.getByAddress(host, address.address)
            }
            val dns = JmDNS.create(namedAddress, host)
            synchronized(this) { if (!closed) return dns.also(members::add) }
            dns.close()
            throw IOException("Discovery closed")
        }

        fun remove(dns: JmDNS) {
            if (synchronized(this) { members.remove(dns) }) closeQuietly(dns)
        }

        override fun close() {
            val open = synchronized(this) {
                closed = true
                members.toList().also { members.clear() }
            }
            if (open.size <= 1) {
                open.forEach(::closeQuietly)
            } else {
                // An interface can take several seconds to finish its goodbye announcements.
                open.map { dns -> CompletableFuture.runAsync { closeQuietly(dns) } }.forEach { it.join() }
            }
        }
    }
}

private fun eligibleAddresses(): List<InetAddress> = try {
    NetworkInterface.getNetworkInterfaces()?.toList().orEmpty().flatMap { adapter ->
        try {
            if (!adapter.isUp || adapter.isLoopback || !adapter.supportsMulticast()) emptyList()
            else {
                val addresses = adapter.inetAddresses.toList().filterNot {
                    it.isAnyLocalAddress || it.isLoopbackAddress || it.isMulticastAddress || isTailnetAddress(it)
                }
                listOfNotNull(
                    addresses.firstOrNull { it is Inet4Address },
                    addresses.firstOrNull { it is Inet6Address && it.isLinkLocalAddress }
                        ?: addresses.firstOrNull { it is Inet6Address },
                )
            }
        } catch (_: IOException) {
            emptyList()
        }
    }
} catch (_: IOException) {
    throw PairingException(PairingFailure.NETWORK)
}
