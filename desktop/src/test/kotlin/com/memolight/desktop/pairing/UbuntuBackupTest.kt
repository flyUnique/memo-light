package com.memolight.desktop.pairing

import com.memolight.desktop.storage.DesktopLibrary
import com.memolight.protocol.BackupSession
import com.memolight.protocol.BatchProgress
import com.memolight.protocol.HostRoute
import com.memolight.protocol.LanConnection
import com.memolight.protocol.ReceiveDecision
import com.memolight.protocol.SendResult
import com.sun.jna.Platform
import java.io.Closeable
import java.net.InetAddress
import java.net.InetSocketAddress
import java.nio.file.Files
import java.nio.file.Path
import java.time.Instant
import javax.net.ssl.SSLContext
import kotlin.test.assertEquals
import kotlin.test.assertIs
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assume.assumeTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class UbuntuBackupTest {
    @get:Rule
    val temporary = TemporaryFolder()

    @Test
    fun ubuntuExchangesAndDeduplicatesOriginalsOverOneTlsPairing() {
        assumeTrue(Platform.isLinux())
        val address = InetAddress.getLoopbackAddress()
        val loopback = LoopbackService(address)
        verifyBidirectionalBackup(HostRoute.Lan(address), loopback)
    }

    @Test
    fun ubuntuUsesTheConfiguredTailnetAddressForBothDirections() {
        assumeTrue(Platform.isLinux())
        val address = System.getenv("MEMOLIGHT_TEST_TAILNET_ADDRESS")
        assumeTrue(address != null)
        verifyBidirectionalBackup(HostRoute.Tailnet(checkNotNull(address)), DesktopMdns())
    }

    @Test
    fun ubuntuExchangesAndDeduplicatesOriginalsThroughTheRelay() {
        assumeTrue(Platform.isLinux())
        val port = System.getenv("MEMOLIGHT_TEST_RELAY_PORT")
        assumeTrue(port != null)
        val route = HostRoute.Relay(
            "localhost", checkNotNull(port).toInt(), checkNotNull(System.getenv("MEMOLIGHT_RELAY_ACCESS_KEY")),
        )
        val previous = installFixtureRelayTrust()
        try {
            val lan = LoopbackService(InetAddress.getLoopbackAddress())
            verifyBidirectionalBackup(route, lan)
        } finally {
            SSLContext.setDefault(previous)
        }
    }

    private fun verifyBidirectionalBackup(route: HostRoute, lan: DesktopLanServices) {
        val root = temporary.root.toPath()
        val source = root.resolve("original.heic")
        checkNotNull(javaClass.getResourceAsStream("/storage/lake-heic-test.heic")).use {
            Files.copy(it, source)
        }
        val copy = Files.copy(source, root.resolve("renamed.heic"))
        val first = DesktopPairing(root.resolve("first"), services = lan)
        val second = DesktopPairing(root.resolve("second"), services = lan)
        val firstLibrary = DesktopLibrary(root.resolve("first-library"), root.resolve("first-cache")).apply { initialize() }
        val secondLibrary = DesktopLibrary(root.resolve("second-library"), root.resolve("second-cache")).apply { initialize() }

        runBlocking(Dispatchers.IO) {
            withTimeout(60_000) {
                val invitation = CompletableDeferred<String>()
                val server = async { first.host(route) { code, _, _ -> invitation.complete(code) } }
                second.join(invitation.await()).use { sender ->
                    server.await().use { receiver ->
                        val approval = async { first.approve(receiver) }
                        second.approve(sender)
                        approval.await()

                        val serverResults = Channel<BatchProgress>(1)
                        val clientResults = Channel<BatchProgress>(1)
                        session(receiver, firstLibrary, serverResults).use { toClient ->
                            session(sender, secondLibrary, clientResults).use { toServer ->
                                assertEquals(
                                    SendResult.Declined,
                                    toServer.send(2, { _, _ -> error("Declined photos should stay unread") }) {},
                                )
                                val stored = BatchProgress(total = 1, stored = 1)
                                val skipped = BatchProgress(total = 1, skipped = 1)
                                suspend fun sendOriginal(path: Path, expected: BatchProgress) {
                                    val sent = toServer.send(1, { _, active -> secondLibrary.prepare(path, active) }) {}
                                    assertEquals(expected, assertIs<SendResult.Completed>(sent).progress)
                                    assertEquals(expected, serverResults.receive())
                                }
                                suspend fun sendBack(path: Path, expected: BatchProgress) {
                                    val sent = toClient.send(1, { _, active -> firstLibrary.prepare(path, active) }) {}
                                    assertEquals(expected, assertIs<SendResult.Completed>(sent).progress)
                                    assertEquals(expected, clientResults.receive())
                                }
                                sendOriginal(source, stored)
                                sendBack(source, stored)
                                sendOriginal(copy, skipped)
                                sendBack(copy, skipped)
                            }
                        }
                    }
                }
            }
        }
        assertEquals(-1L, Files.mismatch(source, firstLibrary.list().single().file))
        assertEquals(-1L, Files.mismatch(source, secondLibrary.list().single().file))
    }

    private fun CoroutineScope.session(
        connection: LanConnection,
        library: DesktopLibrary,
        results: Channel<BatchProgress>,
    ): BackupSession = BackupSession(
        connection, this, library,
        onOffer = { if (it == 1) ReceiveDecision.ACCEPT else ReceiveDecision.DECLINE },
        onReceive = { update, finished -> if (finished) results.trySend(update).getOrThrow() },
        onDisconnected = { results.close() },
    ).also { it.start() }

    private class LoopbackService(private val address: InetAddress) : DesktopLanServices {
        private lateinit var endpoint: InetSocketAddress

        override suspend fun publish(name: String, port: Int, bindAddress: InetAddress?): Closeable {
            endpoint = InetSocketAddress(address, port)
            return Closeable {}
        }

        override suspend fun resolve(name: String, expiresAt: Instant): List<InetSocketAddress> = listOf(endpoint)
    }
}
