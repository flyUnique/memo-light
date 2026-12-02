package com.memolight.protocol

import java.io.File
import java.io.IOException
import java.io.OutputStream
import java.net.ServerSocket
import java.net.Socket
import java.nio.file.Files
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.util.concurrent.Executors
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout

/** The shell harness launches Swift separately. Only TLS and the production v3 session cross the process boundary. */
class AndroidHostInteropTest {
    @Test
    fun exchangesBatchesWithSwift() {
        val directory = System.getenv("MEMOLIGHT_ANDROID_INTEROP_DIR") ?: return
        val root = File(directory)
        val sample = File(requireNotNull(System.getenv("MEMOLIGHT_ANDROID_INTEROP_PHOTO")))
        val channel = System.getenv("MEMOLIGHT_ANDROID_INTEROP_CHANNEL")
        val nearby = channel == "nearby" || channel == "bluetooth"
        val route = when (channel) {
            "bluetooth" -> HostRoute.Bluetooth
            "tailscale" -> HostRoute.Tailnet("100.64.0.1", trustedLoopbackForwarding = true)
            "relay" -> HostRoute.Relay(
                "localhost", requireNotNull(System.getenv("MEMOLIGHT_TEST_RELAY_PORT")).toInt(),
                requireNotNull(System.getenv("MEMOLIGHT_RELAY_ACCESS_KEY")),
            )
            else -> HostRoute.Lan(IPV4_LOOPBACK)
        }
        val relayFactory = if (route is HostRoute.Relay) relayTrust() else null
        withTestIdentity { context, fingerprint ->
            LanHost(context, fingerprint, route, nearby, relayFactory, 120).use { host ->
                host.start()
                val payload = if (nearby) host.nearbyPayload(if (route == HostRoute.Bluetooth) 129 else 0).decodeToString()
                else requireNotNull(host.invitationCode)
                val acceptFrom: (Int) -> Unit = { port ->
                    publish(root, "invitation", "$payload\n$port\n")
                    val accepted = host.accept()
                    accepted.connection.use { connection ->
                        accepted.verificationCode?.let { publish(root, "host-verification", "$it\n") }
                        connection.approve()
                        exchangeBatches(connection, sample, root)
                    }
                }
                if (route == HostRoute.Bluetooth) withBluetoothPeer(host, acceptFrom) else acceptFrom(host.localPort)
            }
        }
    }

    private fun withBluetoothPeer(host: LanHost, pairing: (Int) -> Unit) {
        val worker = Executors.newFixedThreadPool(2)
        val sockets = ConnectionResources()
        fun forward(from: Socket, to: Socket) {
            try { from.getInputStream().copyTo(to.getOutputStream(), PHOTO_CHUNK_SIZE) }
            catch (_: IOException) { /* Closure in either direction ends this simulated wire. */ }
            finally { sockets.close() }
        }
        try {
            val listener = sockets.own(ServerSocket(0, 1, IPV4_LOOPBACK))
            worker.execute {
                try {
                    val swift = sockets.own(listener.accept())
                    val device = sockets.own(host.openBluetoothBridge())
                    worker.execute { forward(swift, device) }
                    forward(device, swift)
                } catch (_: IOException) {
                    host.close()
                }
            }
            pairing(listener.localPort)
        } finally {
            sockets.close()
            worker.shutdownNow()
        }
    }

    private fun exchangeBatches(connection: LanConnection, source: File, work: File) = runBlocking {
        val photo = BackupPhoto(checksum(source), source.length(), source.name)
        val incoming = Channel<BatchProgress>(2)
        val library = File(work, "KotlinLibrary").apply { mkdir() }
        val received = File(library, photo.digest)
        val backup = object : BackupLibrary {
            override fun contains(photo: BackupPhoto): Boolean =
                received.isFile && received.length() == photo.byteCount && checksum(received) == photo.digest

            override fun store(photo: BackupPhoto, body: (OutputStream) -> Unit): Boolean {
                assertTrue(!received.exists())
                val partial = Files.createTempFile(work.toPath(), "kotlin-incoming", ".part").toFile()
                try {
                    partial.outputStream().use(body)
                    if (partial.length() != photo.byteCount || checksum(partial) != photo.digest) {
                        throw PhotoException(PhotoFailure.INTEGRITY)
                    }
                    Files.move(partial.toPath(), received.toPath(), ATOMIC_MOVE)
                    return true
                } finally {
                    partial.delete()
                }
            }
        }
        BackupSession(connection, this, backup, { if (it == 1) ReceiveDecision.ACCEPT else ReceiveDecision.DECLINE }, { progress, finished ->
            if (finished) incoming.trySend(progress).getOrThrow()
        }, { incoming.close(IOException("Swift disconnected")) }).use { session ->
            session.start()
            fun prepare(index: Int, checkActive: () -> Unit): PreparedPhoto {
                assertEquals(0, index)
                checkActive()
                val snapshot = Files.createTempFile(work.toPath(), "kotlin-outgoing", ".tmp").toFile()
                source.copyTo(snapshot, overwrite = true)
                return PreparedPhoto(photo, snapshot)
            }
            withTimeout(90_000) {
                val first = incoming.receive()
                assertEquals(BatchProgress(total = 1, stored = 1), first)
                val outgoing = (session.send(1, ::prepare) {} as SendResult.Completed).progress
                assertEquals(1, outgoing.stored)
                val replay = incoming.receive()
                assertEquals(BatchProgress(total = 1, skipped = 1), replay)
                val outgoingReplay = (session.send(1, ::prepare) {} as SendResult.Completed).progress
                assertEquals(1, outgoingReplay.skipped)
                assertEquals(listOf(photo.digest), library.list()?.toList())
                assertEquals(-1L, Files.mismatch(source.toPath(), received.toPath()))
            }
        }
    }

    private fun publish(root: File, name: String, text: String) {
        val temporary = Files.createTempFile(root.toPath(), "kotlin-pairing", ".tmp")
        try {
            Files.writeString(temporary, text)
            Files.move(temporary, root.toPath().resolve(name), ATOMIC_MOVE)
        } finally {
            Files.deleteIfExists(temporary)
        }
    }
}
