package com.memolight.protocol

import java.io.Closeable
import java.io.InputStream
import java.io.OutputStream
import java.security.MessageDigest
import java.time.Instant
import java.util.Base64
import java.util.Locale
import java.util.UUID

/** Public invitation data read from a nearby device. It carries no reusable pairing credential. */
class NearbyOffer internal constructor(
    internal val id: UUID,
    internal val fingerprint: ByteArray,
    val expiresAt: Instant,
    val psm: Int,
) {
    /** Short label shared by the current invitation and the nearby list. */
    val displayId: String = id.toString().take(6).uppercase(Locale.ROOT)
    val serviceName: String get() = "Memolight-$id"
    val channel: PairingChannel get() = if (psm == 0) PairingChannel.LAN else PairingChannel.BLUETOOTH

    fun checkExpiry(now: Instant = Instant.now()) {
        if (expiresAt <= now) throw PairingException(PairingFailure.EXPIRED)
    }

    internal fun encoded(): ByteArray = (PREFIX + listOf(
        id.toString(), Base64.getEncoder().encodeToString(fingerprint), expiresAt.epochSecond.toString(), psm.toString(),
    ).joinToString("|")).encodeToByteArray()

    internal fun verificationCode(nonce: ByteArray): String {
        val hash = MessageDigest.getInstance("SHA-256").apply {
            update("Memolight nearby verification v1\n".encodeToByteArray())
            update(id.toString().encodeToByteArray())
            update(fingerprint)
            update(nonce)
        }.digest()
        return hash.take(8).joinToString("") { String.format(Locale.ROOT, "%02X", it) }
            .chunked(4).joinToString("-")
    }

    companion object {
        private const val PREFIX = "memolight-nearby:1:"

        fun parse(payload: ByteArray, now: Instant = Instant.now()): NearbyOffer =
            decode(payload).also { it.checkExpiry(now) }

        /** Parses a candidate for [LanConnection.joinNearby]. A stale local clock still requires proof from the pinned host. */
        fun parseForJoin(payload: ByteArray, now: Instant = Instant.now()): NearbyOffer =
            decode(payload).also { localJoinDeadline(it.expiresAt, now) }

        private fun decode(payload: ByteArray): NearbyOffer {
            if (payload.size !in 1..128 || payload.any { it !in 33..126 }) invalid()
            val text = payload.decodeToString()
            if (!text.startsWith(PREFIX)) invalid()
            val fields = text.removePrefix(PREFIX).split('|')
            if (fields.size != 4) invalid()
            val id = try { UUID.fromString(fields[0]) } catch (_: IllegalArgumentException) { invalid() }
            if (id.toString() != fields[0]) invalid()
            val fingerprint = decodePairingKey(fields[1])
            val expiry = fields[2].toLongOrNull()?.takeIf { it in 1..MAX_INVITATION_EXPIRY && it.toString() == fields[2] }
                ?: invalid()
            val psm = fields[3].toIntOrNull()?.takeIf { it in 0..255 && it.toString() == fields[3] } ?: invalid()
            return NearbyOffer(id, fingerprint, Instant.ofEpochSecond(expiry), psm)
        }

        private fun invalid(): Nothing = throw PairingException(PairingFailure.INVALID_CODE)
    }
}

/** A platform byte stream. The connection owns it before [connect] starts and may close it from another thread. */
interface NearbyStream : Closeable {
    fun connect()
    val inputStream: InputStream
    val outputStream: OutputStream
    /** Largest preferred write after connection, in bytes. */
    val writeSize: Int get() = PHOTO_CHUNK_SIZE
}
