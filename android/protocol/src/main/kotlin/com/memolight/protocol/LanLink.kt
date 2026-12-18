package com.memolight.protocol

import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.nio.ByteBuffer
import java.time.Instant
import java.util.UUID
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withTimeoutOrNull

private const val LAN_TAG = 0x8d01L
private const val MIN_PORT = 32768

/** A platform-selected, non-VPN Wi-Fi or Ethernet IPv4 link. Only used for ordinary LAN codes. */
class LanLink private constructor(internal val address: Inet4Address, private val mask: Int) {
    private val ip = ByteBuffer.wrap(address.address).int

    internal fun serviceId(original: UUID, port: Int): UUID {
        if (port !in MIN_PORT..65535) return original
        // Keep the random display ID and UUID variant. The last 48 bits are public, in network order.
        return UUID(
            (original.mostSignificantBits and -0x10000L) or LAN_TAG,
            (original.leastSignificantBits and (-1L shl 48)) or ((ip.toLong() and 0xffffffffL) shl 16) or port.toLong(),
        )
    }

    internal fun destination(id: UUID): InetSocketAddress? {
        if (!id.hasLanTag()) return null
        val port = id.leastSignificantBits.toInt() and 0xffff
        val target = (id.leastSignificantBits ushr 16).toInt()
        if (port < MIN_PORT || target == ip || (target and mask) != (ip and mask) || !usable(target)) return null
        val peer = InetAddress.getByAddress(ByteBuffer.allocate(4).putInt(target).array())
        return if (peer.isSiteLocalAddress) InetSocketAddress(peer, port) else null
    }

    private fun usable(value: Int): Boolean {
        val host = value and mask.inv()
        return host != 0 && host != mask.inv()
    }

    companion object {
        /** Returns null for unsuitable links, leaving DNS-SD available. */
        fun from(address: InetAddress, prefix: Int): LanLink? {
            if (address !is Inet4Address || !address.isSiteLocalAddress || prefix !in 8..30) return null
            return LanLink(address, -1 shl (32 - prefix)).takeIf { it.usable(it.ip) }
        }
    }
}

private fun UUID.hasLanTag(): Boolean = variant() == 2 && mostSignificantBits and 0xffffL == LAN_TAG

// The dialer may only establish pinned TLS. Send the hello once, after this function returns.
internal suspend fun <T : Any> LanInvitation.connectLocal(
    currentLink: () -> LanLink?,
    discover: suspend (String, Instant) -> List<InetSocketAddress>,
    dial: suspend (InetSocketAddress, InetAddress?) -> T,
): T {
    require(channel == PairingChannel.LAN)
    val deadline = localJoinDeadline(expiresAt)
    fun hint(): Pair<InetSocketAddress, InetAddress>? {
        if (!id.hasLanTag()) return null
        val link = currentLink() ?: return null
        return link.destination(id)?.let { it to link.address }
    }

    currentCoroutineContext().ensureActive()
    val initial = hint()
    if (initial != null) {
        try {
            withTimeoutOrNull(3_500) { dial(initial.first, initial.second) }?.let { return it }
        } catch (error: PairingException) {
            if (error.failure != PairingFailure.NETWORK) throw error
        }
    }

    currentCoroutineContext().ensureActive()
    val endpoints = if (initial == null) discover(serviceName, deadline) else {
        try {
            withTimeoutOrNull(5_000) { discover(serviceName, deadline) }.orEmpty()
        } catch (error: PairingException) {
            if (error.failure != PairingFailure.NETWORK) throw error
            emptyList()
        }
    }
    if (endpoints.isEmpty() && initial != null) {
        currentCoroutineContext().ensureActive()
        hint()?.let { return dial(it.first, it.second) }
    }
    for (endpoint in endpoints) {
        currentCoroutineContext().ensureActive()
        try {
            return dial(endpoint, null)
        } catch (error: PairingException) {
            if (error.failure != PairingFailure.NETWORK) throw error
        }
    }
    throw PairingException(PairingFailure.NETWORK)
}
