package com.memolight.windows.nearby

import com.memolight.protocol.NearbyOffer
import com.memolight.protocol.NearbyStream
import com.memolight.protocol.PairingException
import com.memolight.protocol.PairingFailure
import java.io.Closeable
import java.io.FilterOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.Socket
import java.nio.file.Files
import java.nio.file.Path
import java.time.Instant
import java.util.Base64
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlin.coroutines.EmptyCoroutineContext
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeout

/** WinRT adapter. Nearby LAN works with existing mobile/desktop peers and the GATT byte stream with Windows peers. */
internal class DesktopNearby(private val helper: Path? = installedHelper()) {
    private val peers = AtomicReference<Map<String, NearbyCandidate>>(emptyMap())
    val available: Boolean get() = helper?.let(Files::isRegularFile) == true

    suspend fun discover(): List<NearbyOffer> = withTimeout(28_000) {
        peers.set(emptyMap())
        runHelper("scan") { child ->
            val candidates = LinkedHashMap<String, NearbyCandidate>()
            while (true) {
                val line = child.inputStream.readBoundedLine() ?: break
                val candidate = NearbyCandidate.parse(line) ?: continue
                if (candidates.size < 24) candidates.putIfAbsent(candidate.offer.serviceName, candidate)
            }
            if (child.waitFor() != 0) throw bluetoothFailure()
            peers.set(candidates)
            candidates.values.map(NearbyCandidate::offer)
        }
    }

    suspend fun publish(payload: ByteArray, expiresAt: Instant): Closeable =
        publish("L", payload, expiresAt, openBridge = null)

    suspend fun publishBluetooth(payload: ByteArray, expiresAt: Instant, openBridge: () -> Socket): Closeable =
        publish("W", payload, expiresAt, openBridge)

    fun openStream(offer: NearbyOffer): NearbyStream {
        offer.checkExpiry()
        val candidate = peers.get()[offer.serviceName]?.takeIf { it.offer === offer && it.isWindowsTransport }
            ?: throw bluetoothFailure()
        return PeerStream(candidate)
    }

    private suspend fun publish(
        mode: String,
        payload: ByteArray,
        expiresAt: Instant,
        openBridge: (() -> Socket)?,
    ): Closeable {
        val offer = NearbyOffer.parse(payload)
        require(offer.expiresAt == expiresAt && offer.psm == if (openBridge == null) 0 else WINDOWS_GATT_PSM)
        return withTimeout(10_000) {
            runHelper("publish", mode, expiresAt.epochSecond.toString(), keep = true) { child ->
                child.outputStream.write(payload.size)
                child.outputStream.write(payload)
                child.outputStream.flush()
                if (child.inputStream.readBoundedLine() != "READY") throw bluetoothFailure()
                Publication(child, openBridge)
            }
        }
    }

    private inner class PeerStream(private val candidate: NearbyCandidate) : NearbyStream {
        private val closed = AtomicBoolean()
        private val child = AtomicReference<Process?>()

        override fun connect() {
            candidate.offer.checkExpiry()
            if (closed.get()) throw bluetoothFailure()
            val started = start("connect", candidate.address.toString(), candidate.addressType)
            if (!child.compareAndSet(null, started) || closed.get()) {
                started.destroyForcibly()
                throw bluetoothFailure()
            }
            try {
                started.outputStream.flush()
                val current = started.inputStream.readBoundedLine()
                if (current != "OFFER ${Base64.getEncoder().encodeToString(candidate.payload)}") {
                    throw bluetoothFailure()
                }
                candidate.offer.checkExpiry()
            } catch (error: IOException) {
                close()
                throw error
            }
        }

        override val inputStream: InputStream
            get() = child.get()?.inputStream ?: throw bluetoothFailure()
        override val outputStream: OutputStream
            get() = child.get()?.outputStream?.let(::ImmediateOutput) ?: throw bluetoothFailure()
        override fun close() {
            closed.set(true)
            child.getAndSet(null)?.destroyForcibly()
        }
    }

    private class Publication(
        private val child: Process,
        openBridge: (() -> Socket)?,
    ) : Closeable {
        private val stopped = AtomicBoolean()
        private val bridge = AtomicReference<Socket?>()

        init {
            if (openBridge != null) {
                Dispatchers.IO.dispatch(EmptyCoroutineContext) {
                    try {
                        if (child.inputStream.readBoundedLine() != "LINK" || stopped.get()) return@dispatch
                        val socket = openBridge()
                        bridge.set(socket)
                        if (stopped.get()) {
                            socket.close()
                            return@dispatch
                        }
                        Dispatchers.IO.dispatch(EmptyCoroutineContext) {
                            try {
                                socket.getInputStream().transferTo(ImmediateOutput(child.outputStream))
                            } catch (_: IOException) {
                                // Closing the owned socket releases both directions.
                            } finally {
                                close()
                            }
                        }
                        child.inputStream.transferTo(socket.getOutputStream())
                    } catch (_: IOException) {
                        // The shared pairing/session observes the bridge closing.
                    } finally {
                        close()
                    }
                }
            }
        }

        override fun close() {
            if (!stopped.compareAndSet(false, true)) return
            child.destroyForcibly()
            runCatching { bridge.getAndSet(null)?.close() }
        }
    }

    private fun start(vararg arguments: String): Process {
        val path = helper ?: throw bluetoothFailure()
        return try {
            ProcessBuilder(listOf(path.toString()) + arguments)
                .redirectError(ProcessBuilder.Redirect.DISCARD)
                .start()
        } catch (_: IOException) {
            throw bluetoothFailure()
        }
    }

    private suspend fun <T> runHelper(
        vararg arguments: String,
        keep: Boolean = false,
        action: (Process) -> T,
    ): T = suspendCancellableCoroutine { continuation ->
        val current = AtomicReference<Process?>()
        continuation.invokeOnCancellation { current.getAndSet(null)?.destroyForcibly() }
        Dispatchers.IO.dispatch(continuation.context) {
            if (!continuation.isActive) return@dispatch
            var started: Process? = null
            var handedOff = false
            try {
                started = start(*arguments)
                current.set(started)
                if (!continuation.isActive) return@dispatch
                val result = action(started)
                handedOff = keep
                continuation.resume(result) { _, _, _ -> started.destroyForcibly() }
            } catch (error: Exception) {
                continuation.resumeWithException(error)
            } finally {
                if (!handedOff) started?.destroyForcibly()
            }
        }
    }

    companion object {
        private fun installedHelper(): Path? {
            if (!System.getProperty("os.name").lowercase(Locale.ROOT).startsWith("windows")) return null
            val candidates = listOfNotNull(
                System.getenv("MEMOLIGHT_WINDOWS_NEARBY_HELPER")?.let(Path::of),
                System.getProperty("compose.application.resources.dir")?.let { Path.of(it, "NearbyBridge.exe") },
                Path.of(System.getProperty("java.home")).parent?.resolve("app/NearbyBridge.exe"),
            )
            return candidates.firstOrNull(Files::isRegularFile)?.toAbsolutePath()
        }
    }
}

internal const val WINDOWS_GATT_PSM = 255

/** Java process stdin may buffer. Dispatch each short TLS record immediately in both handshake roles. */
private class ImmediateOutput(destination: OutputStream) : FilterOutputStream(destination) {
    override fun write(value: Int) {
        out.write(value)
        out.flush()
    }

    override fun write(bytes: ByteArray, offset: Int, count: Int) {
        out.write(bytes, offset, count)
        out.flush()
    }
}

/** The sentinel is meaningful only on the Windows service UUID. Mobile LE CoC offers use a distinct transport. */
internal data class NearbyCandidate(
    val offer: NearbyOffer,
    val isWindowsTransport: Boolean,
    val address: Long,
    val addressType: String,
    val payload: ByteArray,
) {
    companion object {
        fun parse(line: String, now: Instant = Instant.now()): NearbyCandidate? {
            val fields = line.split(' ')
            if (fields.size != 4 || fields[0] !in setOf("L", "W") || fields[2] !in setOf("P", "R", "U")) return null
            val address = fields[1].toLongOrNull()?.takeIf { it in 1..0xffffffffffffL } ?: return null
            if (fields[3].length !in 1..172) return null
            val payload = try {
                Base64.getDecoder().decode(fields[3])
            } catch (_: IllegalArgumentException) {
                return null
            }
            val offer = try {
                NearbyOffer.parse(payload, now)
            } catch (_: PairingException) {
                return null
            }
            val isWindowsTransport = fields[0] == "W"
            if (offer.psm != if (isWindowsTransport) WINDOWS_GATT_PSM else 0) return null
            return NearbyCandidate(offer, isWindowsTransport, address, fields[2], payload)
        }
    }
}

private fun InputStream.readBoundedLine(): String? {
    val text = StringBuilder()
    repeat(256) {
        when (val byte = read()) {
            -1 -> if (text.isEmpty()) return null else throw bluetoothFailure()
            10 -> return text.toString().removeSuffix("\r")
            in 13..126 -> text.append(byte.toChar())
            else -> throw bluetoothFailure()
        }
    }
    throw bluetoothFailure()
}

private fun bluetoothFailure(): PairingException = PairingException(PairingFailure.BLUETOOTH)
