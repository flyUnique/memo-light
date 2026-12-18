package com.memolight.protocol

import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.UnknownHostException
import java.time.Instant
import java.util.Base64
import java.util.UUID

enum class PairingFailure { INVALID_CODE, EXPIRED, CLOCK_MISMATCH, IDENTITY, VERSION, NETWORK, TAILSCALE, RELAY, BLUETOOTH }
enum class PairingChannel { LAN, TAILSCALE, RELAY, BLUETOOTH }

internal const val MAX_INVITATION_EXPIRY = 253_402_300_799L

class PairingException(val failure: PairingFailure) : IOException(failure.name)

/** Lookup budget for a local join only. The original expiry remains authoritative on the pinned host. */
fun localJoinDeadline(expiresAt: Instant, now: Instant = Instant.now()): Instant {
    if (expiresAt <= now.minusSeconds(86_400)) throw PairingException(PairingFailure.EXPIRED)
    return maxOf(expiresAt, now.plusMillis(PAIRING_TIMEOUT_MS.toLong()))
}

internal sealed interface Destination {
    data object Bonjour : Destination
    class Tailnet(val endpoint: InetSocketAddress) : Destination
    class Relay(val host: String, val port: Int, val ticket: ByteArray) : Destination
}

/** A single-use invitation. Credentials stay in memory and are never formatted for display. */
class LanInvitation internal constructor(
    internal val id: UUID,
    internal val token: String,
    internal val fingerprint: ByteArray,
    val expiresAt: Instant,
    internal val destination: Destination,
) {
    /** Public hint shared with the other participant for this invitation only. */
    val displayId: String get() = id.toString().take(6).uppercase()
    val serviceName: String get() = "Memolight-$id"
    val channel: PairingChannel
        get() = when (destination) {
            Destination.Bonjour -> PairingChannel.LAN
            is Destination.Tailnet -> PairingChannel.TAILSCALE
            is Destination.Relay -> PairingChannel.RELAY
        }

    fun checkExpiry(now: Instant = Instant.now()) {
        if (expiresAt <= now) throw PairingException(PairingFailure.EXPIRED)
    }

    internal fun encoded(): String {
        val encoder = Base64.getEncoder()
        val fields = listOf(id.toString(), token, encoder.encodeToString(fingerprint), expiresAt.epochSecond.toString())
        val routed = when (val route = destination) {
            Destination.Bonjour -> return LOCAL_PREFIX + fields.joinToString(":")
            is Destination.Tailnet -> listOf("tailscale", route.endpoint.address.hostAddress, route.endpoint.port.toString())
            is Destination.Relay -> listOf("relay", route.host, route.port.toString(), encoder.encodeToString(route.ticket))
        }
        return ROUTED_PREFIX + (fields + routed).joinToString("|")
    }

    companion object {
        const val SERVICE_TYPE = "_memolight._tcp"
        private const val LOCAL_PREFIX = "memolight-backup:1:"
        private const val ROUTED_PREFIX = "memolight-backup:2:"
        private val numericName = Regex("(?:0x[0-9a-f]+|[0-9]+)(?:\\.(?:0x[0-9a-f]+|[0-9]+))*")
        private val hostLabel = Regex("[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?")
        private val ipv6Characters = Regex("[0-9a-f:.]+")
        private val tailnetPrefix = byteArrayOf(0xfd.toByte(), 0x7a, 0x11, 0x5c, 0xa1.toByte(), 0xe0.toByte())

        fun parse(raw: String, now: Instant = Instant.now()): LanInvitation =
            decode(raw).also { it.checkExpiry(now) }

        /** Parses a candidate for [LanConnection.join]. Only local candidates can ask a pinned host to verify expiry. */
        fun parseForJoin(raw: String, now: Instant = Instant.now()): LanInvitation =
            decode(raw).also {
                if (it.channel == PairingChannel.LAN) localJoinDeadline(it.expiresAt, now) else it.checkExpiry(now)
            }

        private fun decode(raw: String): LanInvitation {
            if (raw.length > 1024) invalid()
            val code = raw.trim()
            val fields: List<String>
            val destination: Destination
            when {
                code.startsWith(LOCAL_PREFIX) && code.encodeToByteArray().size <= 256 -> {
                    fields = code.removePrefix(LOCAL_PREFIX).split(':')
                    if (fields.size != 4) invalid()
                    destination = Destination.Bonjour
                }
                code.startsWith(ROUTED_PREFIX) && code.encodeToByteArray().size <= 512 -> {
                    fields = code.removePrefix(ROUTED_PREFIX).split('|')
                    destination = routed(fields)
                }
                else -> invalid()
            }
            val id = try {
                UUID.fromString(fields[0]).also {
                    if (!it.toString().equals(fields[0], ignoreCase = true)) invalid()
                }
            } catch (_: IllegalArgumentException) {
                invalid()
            }
            decodePairingKey(fields[1])
            val fingerprint = decodePairingKey(fields[2])
            val expiry = fields[3].toLongOrNull()?.takeIf { it in 1..MAX_INVITATION_EXPIRY } ?: invalid()
            return LanInvitation(id, fields[1], fingerprint, Instant.ofEpochSecond(expiry), destination)
        }

        private fun routed(fields: List<String>): Destination {
            if (fields.size !in 7..8) invalid()
            val port = fields[6].toIntOrNull()?.takeIf { it in 1..65535 } ?: invalid()
            return when {
                fields[4] == "tailscale" && fields.size == 7 -> {
                    Destination.Tailnet(InetSocketAddress(tailnetAddress(fields[5]), port))
                }
                fields[4] == "relay" && fields.size == 8 -> relayDestination(fields[5], port, decodePairingKey(fields[7]))
                else -> invalid()
            }
        }

        /** Checks a numeric Tailscale address without performing a DNS lookup. */
        fun tailnetAddress(host: String): InetAddress {
            val literal = hostLiteral(host)
            val address = numericAddress(literal) ?: invalid()
            if (!isTailnet(address.address, ':' in literal)) invalid()
            return address
        }

        internal fun relayDestination(host: String, port: Int, ticket: ByteArray): Destination.Relay {
            if (port !in 1..65535) invalid()
            return Destination.Relay(relayHost(host), port, ticket)
        }

        /** Normalizes a relay endpoint name or address without contacting the server. */
        fun relayHost(host: String): String {
            val literal = hostLiteral(host)
            return if (numericAddress(literal) != null) literal else dnsName(literal)
        }

        private fun hostLiteral(raw: String): String {
            val host = raw.trim().lowercase()
            if (host.any { it !in '!'..'~' }) invalid()
            return if (host.startsWith('[') && host.endsWith(']')) {
                host.substring(1, host.lastIndex).also { if (':' !in it) invalid() }
            } else host
        }

        private fun numericAddress(host: String): InetAddress? {
            if (':' in host) {
                if (!ipv6Characters.matches(host)) invalid()
                return try { InetAddress.getByName(host) } catch (_: UnknownHostException) { invalid() }
            }
            val parts = host.split('.')
            if (parts.size != 4) return null
            val bytes = ByteArray(4)
            for ((index, part) in parts.withIndex()) {
                val number = part.toIntOrNull() ?: return null
                if (number !in 0..255 || number.toString() != part) return null
                bytes[index] = number.toByte()
            }
            return InetAddress.getByAddress(bytes)
        }

        private fun isTailnet(bytes: ByteArray, ipv6: Boolean): Boolean =
            if (ipv6) bytes.size == 16 && tailnetPrefix.indices.all { bytes[it] == tailnetPrefix[it] }
            else bytes.size == 4 && bytes[0] == 100.toByte() && bytes[1] in 64..127

        private fun dnsName(host: String): String {
            val name = host.removeSuffix(".")
            if (name.length !in 1..253 || numericName.matches(name) || !name.split('.').all(hostLabel::matches)) invalid()
            return name
        }

        private fun invalid(): Nothing = throw PairingException(PairingFailure.INVALID_CODE)
    }
}

internal fun decodePairingKey(encoded: String): ByteArray {
    val decoded = try { Base64.getDecoder().decode(encoded) } catch (_: IllegalArgumentException) {
        throw PairingException(PairingFailure.INVALID_CODE)
    }
    if (decoded.size != 32 || Base64.getEncoder().encodeToString(decoded) != encoded) {
        throw PairingException(PairingFailure.INVALID_CODE)
    }
    return decoded
}
