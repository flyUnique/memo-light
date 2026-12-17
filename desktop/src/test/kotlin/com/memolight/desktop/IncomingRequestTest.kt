package com.memolight.desktop

import com.memolight.protocol.BackupSession
import com.memolight.protocol.LanConnection
import com.memolight.protocol.HostRoute
import com.memolight.protocol.LanHost
import com.memolight.protocol.ReceiveDecision
import com.memolight.protocol.SendResult
import com.memolight.desktop.pairing.DesktopIdentity
import com.memolight.desktop.pairing.DesktopLanServices
import com.memolight.desktop.pairing.DesktopPairing
import com.memolight.desktop.storage.DesktopLibrary
import com.memolight.desktop.storage.DesktopSettings
import com.memolight.desktop.storage.SecretProtection
import java.io.Closeable
import java.awt.image.BufferedImage
import java.nio.file.Files
import javax.imageio.ImageIO
import java.net.InetAddress
import java.net.InetSocketAddress
import java.time.Instant
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlin.test.assertNotNull
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class IncomingRequestTest {
    @get:Rule
    val temporary = TemporaryFolder()

    @Test
    fun incomingTlsOfferKeepsSettingsOpenUntilTheUserViewsTheRequest() = withPair { workspace, peer, scope ->
        val device = workspace.state.value.devices.single()
        withContext(Dispatchers.Main) { workspace.navigate(Page.SETTINGS) }
        BackupSession(peer, scope, library(), { ReceiveDecision.DECLINE }, { _, _ -> }, {}).use { sender ->
            sender.start()
            val offered = async { sender.send(1, { _, _ -> error("Declined originals must not be prepared") }, {}) }
            val visible = workspace.state.first { it.incoming != null }
            assertEquals(Page.SETTINGS, visible.page)
            val incoming = assertNotNull(visible.incoming)
            assertEquals(device.id, incoming.id)
            assertEquals(1, incoming.count)
            withContext(Dispatchers.Main) { workspace.decide(Incoming(device.id, 1), false) }
            assertEquals(incoming, workspace.state.value.incoming)
            withContext(Dispatchers.Main) {
                workspace.viewIncoming(Incoming(device.id, 1))
                workspace.decide(incoming, false)
            }
            assertEquals(Page.SETTINGS, workspace.state.value.page)
            assertEquals(incoming, workspace.state.value.incoming)
            withContext(Dispatchers.Main) { workspace.viewIncoming(incoming) }
            assertEquals(Page.WORKBENCH, workspace.state.value.page)
            assertEquals(incoming, workspace.state.value.viewedRequest)
            withContext(Dispatchers.Main) { workspace.decide(incoming, false) }
            assertEquals(SendResult.Declined, offered.await())
            val repeated = async { sender.send(1, { _, _ -> error("Declined originals must not be prepared") }, {}) }
            val next = assertNotNull(workspace.state.first { it.incoming != null }.incoming)
            withContext(Dispatchers.Main) {
                workspace.viewIncoming(incoming)
                assertEquals(null, workspace.state.value.viewedRequest)
                workspace.viewIncoming(next)
                workspace.decide(incoming, false)
                assertEquals(next, workspace.state.value.incoming)
                workspace.decide(next, false)
            }
            assertEquals(SendResult.Declined, repeated.await())
            assertTrue(workspace.state.value.devices.single().connected)
        }
    }

    @Test
    fun savedLibraryIsNeverRecreatedAndCanBeReopenedOrExplicitlyReplaced() = runBlocking {
        withTimeout(10_000) {
            val data = temporary.root.toPath().resolve("data")
            val mount = temporary.newFolder("drive").toPath()
            val root = mount.resolve("Memolight")
            val identity = DesktopLibrary(root, data.resolve("cache")).initialize()
            DesktopSettings(data).saveFolder(root, identity)
            val removed = Files.move(root, mount.resolve("removed"))
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
            val workspace = DesktopWorkspace(scope, data)
            try {
                withContext(Dispatchers.Main) { workspace.navigate(Page.LIBRARY) }
                val offline = workspace.state.first { it.folderUnavailable }
                assertEquals("请重新连接备份盘或选择接收位置。", offline.libraryFeedback)
                assertFalse(Files.exists(root))
                Files.move(removed, root)
                withContext(Dispatchers.Main) { workspace.refreshLibrary() }
                workspace.state.first { !it.libraryLoading && !it.folderUnavailable }
                Files.move(root, removed)
                val replacement = DesktopLibrary(root, data.resolve("cache")).initialize()
                assertTrue(replacement != identity)
                withContext(Dispatchers.Main) {
                    workspace.navigate(Page.WORKBENCH)
                    workspace.navigate(Page.LIBRARY)
                }
                workspace.state.first { it.libraryFeedback != null }
                assertEquals(identity, DesktopSettings(data).load().folderIdentity)
                withContext(Dispatchers.Main) { workspace.saveFolder(mount) }
                workspace.state.first { !it.savingFolder && it.settings.folderIdentity == replacement }
                assertEquals(replacement, DesktopSettings(data).load().folderIdentity)
                assertTrue(Files.exists(removed.resolve(".memolight-format")))
            } finally {
                withContext(Dispatchers.Main) { workspace.shutdown() }
                scope.cancel()
            }
        }
    }

    @Test
    fun retryAndReplaySendOnlyThePreviousSelectionUntilAnExplicitDraftSubmission() = withPair { workspace, peer, scope ->
        val remote = library()
        val choices = Channel<ReceiveDecision>(Channel.UNLIMITED)
        val original = temporary.newFile("lake.png").toPath()
        val draft = temporary.newFile("coast.png").toPath()
        val sample = BufferedImage(12, 12, BufferedImage.TYPE_INT_RGB)
        ImageIO.write(sample, "png", original.toFile())
        sample.setRGB(1, 1, 0x336699)
        ImageIO.write(sample, "png", draft.toFile())
        BackupSession(peer, scope, remote, { choices.receive() }, { _, _ -> }, {}).use { receiver ->
            receiver.start()
            suspend fun submit(decision: ReceiveDecision, retry: Boolean = false, review: Boolean = false): DeviceState {
                choices.send(decision)
                withContext(Dispatchers.Main) {
                    val displayed = workspace.state.value
                    if (retry) workspace.retry(displayed.devices.single()) else workspace.send(displayed)
                    val pending = workspace.state.value.review
                    assertEquals(review, pending != null)
                    if (pending != null) {
                        assertEquals(listOf(original), pending.selection.files)
                        workspace.confirmReview(pending)
                    }
                }
                return workspace.state.first { !it.devices.single().sending }.devices.single()
            }
            withContext(Dispatchers.Main) { workspace.setSelection(listOf(original)) }
            val rejected = submit(ReceiveDecision.DECLINE)
            assertEquals("对方已拒绝本批", rejected.sendNotice)
            assertTrue(remote.list().isEmpty())
            withContext(Dispatchers.Main) {
                workspace.send(workspace.state.value)
                val review = assertNotNull(workspace.state.value.review)
                assertFalse(workspace.state.value.devices.single().sending)
                workspace.cancelReview(review)
                workspace.confirmReview(review)
                assertEquals(rejected, workspace.state.value.devices.single())
                workspace.setSelection(listOf(draft))
            }
            assertEquals(1, submit(ReceiveDecision.ACCEPT, retry = true, review = true).sent?.stored)
            assertEquals(-1L, Files.mismatch(original, remote.list().single().file))
            assertEquals(1, submit(ReceiveDecision.ACCEPT, retry = true).sent?.skipped)
            assertEquals(-1L, Files.mismatch(original, remote.list().single().file))
            assertEquals(listOf(draft), workspace.state.value.selection?.files)
            assertEquals(1, submit(ReceiveDecision.ACCEPT).sent?.stored)
            assertEquals(2, remote.list().size)
            assertTrue(remote.list().any { Files.mismatch(draft, it.file) == -1L })

            val folder = temporary.newFolder("local").toPath()
            withContext(Dispatchers.Main) { workspace.saveFolder(folder) }
            workspace.state.first { !it.savingFolder }
            suspend fun receive(accept: Boolean): DeviceState {
                val sending = async { receiver.send(1, { _, check -> remote.prepare(original, check) }) {} }
                val incoming = workspace.state.first { it.incoming != null }
                assertFalse(incoming.canSend)
                withContext(Dispatchers.Main) {
                    val request = assertNotNull(incoming.incoming)
                    workspace.viewIncoming(request)
                    workspace.decide(request, accept)
                }
                val result = sending.await()
                if (accept) assertTrue(result is SendResult.Completed) else assertEquals(SendResult.Declined, result)
                return workspace.state.first { !it.devices.single().receiving }.devices.single()
            }
            val saved = receive(true)
            assertEquals(1, saved.received?.stored)
            val declined = receive(false)
            assertTrue(declined.declined)
            assertEquals(saved.received, declined.received)
            assertEquals(saved.sent, declined.sent)

            Files.delete(draft)
            val unavailable = submit(ReceiveDecision.ACCEPT, retry = true)
            assertEquals(listOf(0), unavailable.sent?.failedIndices)
            assertEquals(1, unavailable.sent?.failed)
            withContext(Dispatchers.Main) {
                workspace.disconnect(unavailable.id)
                assertEquals(unavailable.id, workspace.state.value.pairing?.replacement)
                workspace.beginPairing()
                assertEquals(null, workspace.state.value.pairing?.replacement)
                workspace.beginPairing(unavailable.id)
                workspace.cancelPairing()
                assertEquals(unavailable.lastSelection, workspace.state.value.devices.single().lastSelection)
            }
        }
    }

    private fun library(): DesktopLibrary {
        val root = temporary.root.toPath()
        return DesktopLibrary(root.resolve("remote"), root.resolve("cache")).apply { initialize() }
    }

    private fun withPair(body: suspend CoroutineScope.(DesktopWorkspace, LanConnection, CoroutineScope) -> Unit) = runBlocking {
        withTimeout(15_000) {
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
            val desktop = temporary.root.toPath().resolve("desktop")
            val loopback = InetAddress.getByName("127.0.0.1")
            val identity = DesktopIdentity.load(temporary.root.toPath().resolve("identity"), FixtureProtection)
            LanHost(identity.context, identity.fingerprint, HostRoute.Lan(loopback)).use { host ->
                host.start()
                val mdns = object : DesktopLanServices {
                    override suspend fun publish(name: String, port: Int, bindAddress: InetAddress?): Closeable =
                        error("The fixture only joins an invitation")

                    override suspend fun resolve(name: String, expiresAt: Instant): List<InetSocketAddress> =
                        listOf(InetSocketAddress(loopback, host.localPort))
                }
                val workspace = DesktopWorkspace(scope, desktop, DesktopPairing(desktop, FixtureProtection, mdns))
                try {
                    val pending = async(Dispatchers.IO) { host.accept().connection }
                    withContext(Dispatchers.Main) { workspace.join(assertNotNull(host.invitationCode)) }
                    pending.await().use { peer ->
                        workspace.state.first { it.pairing?.phase == PairingPhase.CONFIRMING }
                        val approved = async(Dispatchers.IO) { peer.approve() }
                        withContext(Dispatchers.Main) { workspace.confirmPairing() }
                        approved.await()
                        val device = workspace.state.first { it.devices.any(DeviceState::connected) }.devices.single()
                        assertEquals(peer.displayId, device.displayId)
                        body(workspace, peer, scope)
                    }
                } finally {
                    withContext(Dispatchers.Main) { workspace.shutdown() }
                    scope.cancel()
                }
            }
        }
    }

    private object FixtureProtection : SecretProtection {
        override fun protect(bytes: ByteArray, context: ByteArray) = bytes.copyOf()
        override fun unprotect(bytes: ByteArray, context: ByteArray) = bytes.copyOf()
    }
}
