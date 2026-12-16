package com.memolight.desktop.pairing

import com.memolight.protocol.BackupSession
import com.memolight.protocol.BatchProgress
import com.memolight.protocol.HostRoute
import com.memolight.protocol.LanConnection
import com.memolight.protocol.PreparedPhoto
import com.memolight.protocol.ReceiveDecision
import com.memolight.protocol.SendResult
import com.memolight.desktop.storage.DesktopLibrary
import com.memolight.desktop.storage.SecretProtection
import java.io.IOException
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.security.KeyStore
import java.security.cert.CertificateFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.TrustManagerFactory
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout

/** The real macOS counterpart runs in another process. The fixture isolates local identity storage from DPAPI. */
class DesktopSwiftInteropTest {
    @Test
    fun desktopExchangesPhotosWithSwiftOverDiscoveredTlsEndpoint() {
        val mode = System.getenv("MEMOLIGHT_WINDOWS_INTEROP_MODE") ?: return
        val work = Path.of(requireNotNull(System.getenv("MEMOLIGHT_ANDROID_INTEROP_DIR")))
        val photo = Path.of(requireNotNull(System.getenv("MEMOLIGHT_ANDROID_INTEROP_PHOTO")))
        val relay = System.getenv("MEMOLIGHT_ANDROID_INTEROP_CHANNEL") == "relay"
        val cache = work.resolve("WindowsSnapshots")
        val library = DesktopLibrary(work.resolve("WindowsLibrary"), cache).apply { initialize() }
        val services = DesktopMdns()
        val desktop = DesktopPairing(work.resolve("WindowsIdentity"), FixtureProtection, services)
        val oldContext = if (relay) installFixtureRelayTrust() else null
        try {
            runBlocking {
                withTimeout(90_000) {
                    if (mode == "swift") {
                        desktop.join(Files.readAllLines(work.resolve("invitation")).first()).use {
                            desktop.approve(it)
                            exchange(it, library, photo, desktopStarts = true)
                        }
                    } else {
                        val invitation = CompletableDeferred<String>()
                        val route = if (relay) HostRoute.Relay(
                            "localhost", requireNotNull(System.getenv("MEMOLIGHT_TEST_RELAY_PORT")).toInt(),
                            requireNotNull(System.getenv("MEMOLIGHT_RELAY_ACCESS_KEY")),
                        ) else HostRoute.Lan()
                        val accepting = async {
                            desktop.host(route) { code, _, miniProgramCode ->
                                invitation.complete(if (mode == "wechat") checkNotNull(miniProgramCode) else code)
                            }
                        }
                        val code = invitation.await()
                        val pending = Files.createTempFile(work, "windows-invitation-", ".tmp")
                        try {
                            Files.writeString(pending, "$code\n0\n")
                            Files.move(pending, work.resolve("invitation"), ATOMIC_MOVE)
                        } finally {
                            Files.deleteIfExists(pending)
                        }
                        accepting.await().use {
                            desktop.approve(it)
                            exchange(it, library, photo, desktopStarts = false)
                        }
                    }
                }
            }
        } finally {
            if (oldContext != null) SSLContext.setDefault(oldContext)
        }
    }

    private suspend fun exchange(
        connection: LanConnection,
        library: DesktopLibrary,
        photo: Path,
        desktopStarts: Boolean,
    ) = coroutineScope {
        val received = Channel<BatchProgress>(2)
        BackupSession(
            connection, this, library,
            { if (it == 1) ReceiveDecision.ACCEPT else ReceiveDecision.DECLINE },
            { update, finished -> if (finished) received.trySend(update).getOrThrow() },
            { received.close(IOException("Swift peer disconnected")) },
        ).use { session ->
            session.start()
            fun prepare(index: Int, active: () -> Unit): PreparedPhoto {
                assertEquals(0, index)
                return library.prepare(photo, active)
            }
            suspend fun sendStored() {
                val first = assertIs<SendResult.Completed>(session.send(1, ::prepare) {}).progress
                assertEquals(1, first.stored)
            }
            if (desktopStarts) {
                assertEquals(SendResult.Declined, session.send(2, { _, _ -> error("The batch was declined") }) {})
                sendStored()
                assertEquals(BatchProgress(total = 1, stored = 1), received.receive())
                val replay = assertIs<SendResult.Completed>(session.send(1, ::prepare) {}).progress
                assertEquals(1, replay.skipped)
            } else {
                assertEquals(BatchProgress(total = 1, stored = 1), received.receive())
                sendStored()
                assertEquals(BatchProgress(total = 1, skipped = 1), received.receive())
                val replay = assertIs<SendResult.Completed>(session.send(1, ::prepare) {}).progress
                assertEquals(1, replay.skipped)
            }
            withContext(Dispatchers.IO) {
                val record = library.list().single()
                assertEquals(-1L, Files.mismatch(photo, record.file))
            }
        }
    }

    private object FixtureProtection : SecretProtection {
        override fun protect(bytes: ByteArray, context: ByteArray): ByteArray = bytes.copyOf()
        override fun unprotect(bytes: ByteArray, context: ByteArray): ByteArray = bytes.copyOf()
    }
}

internal fun installFixtureRelayTrust(): SSLContext {
    val file = Path.of(requireNotNull(System.getenv("MEMOLIGHT_TEST_RELAY_CA")))
    val certificate = Files.newInputStream(file).use {
        CertificateFactory.getInstance("X.509").generateCertificate(it)
    }
    val roots = KeyStore.getInstance(KeyStore.getDefaultType()).apply {
        load(null, null)
        setCertificateEntry("interop-ca", certificate)
    }
    val managers = TrustManagerFactory.getInstance(TrustManagerFactory.getDefaultAlgorithm()).apply { init(roots) }
    val previous = SSLContext.getDefault()
    SSLContext.setDefault(SSLContext.getInstance("TLS").apply { init(null, managers.trustManagers, null) })
    return previous
}
