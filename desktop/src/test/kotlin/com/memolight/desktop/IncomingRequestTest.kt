package com.memolight.desktop

import com.memolight.protocol.BackupLibrary
import com.memolight.protocol.BackupPhoto
import com.memolight.protocol.BackupSession
import com.memolight.protocol.HostRoute
import com.memolight.protocol.LanHost
import com.memolight.protocol.ReceiveDecision
import com.memolight.protocol.SendResult
import com.memolight.desktop.pairing.DesktopIdentity
import com.memolight.desktop.pairing.DesktopLanServices
import com.memolight.desktop.pairing.DesktopPairing
import com.memolight.desktop.storage.SecretProtection
import java.io.Closeable
import java.io.OutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.time.Instant
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.first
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
    fun incomingTlsOfferKeepsSettingsOpenUntilTheUserViewsTheRequest() = runBlocking {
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
                        withContext(Dispatchers.Main) { workspace.navigate(Page.SETTINGS) }

                        BackupSession(peer, scope, FixtureLibrary, { ReceiveDecision.DECLINE }, { _, _ -> }, {}).use { sender ->
                            sender.start()
                            val offered = async { sender.send(1, { _, _ -> error("Declined originals must not be prepared") }, {}) }
                            val visible = workspace.state.first { it.incoming != null }
                            assertEquals(Page.SETTINGS, visible.page)
                            assertEquals(Incoming(device.id, 1), visible.incoming)
                            withContext(Dispatchers.Main) { workspace.navigate(Page.WORKBENCH) }
                            assertEquals(visible.incoming, workspace.state.value.incoming)
                            withContext(Dispatchers.Main) { workspace.decide(false) }
                            assertEquals(SendResult.Declined, offered.await())
                        }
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

    private object FixtureLibrary : BackupLibrary {
        override fun contains(photo: BackupPhoto) = false
        override fun store(photo: BackupPhoto, body: (OutputStream) -> Unit): Boolean = error("No file should be stored")
    }
}
