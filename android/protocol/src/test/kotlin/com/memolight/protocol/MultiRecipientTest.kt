package com.memolight.protocol

import java.io.IOException
import java.io.File
import java.io.OutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicInteger
import javax.net.ssl.SSLContext
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertIs
import kotlin.test.assertNull

class MultiRecipientTest {
    @Test
    fun `one refusal leaves the other recipient complete and retry uses the refused connection only`() =
        withTestIdentity { context, fingerprint ->
            runBlocking {
                withTimeout(15_000) {
                    val bytes = byteArrayOf(1, 2, 3, 4, 5)
                    val file = File.createTempFile("shared-recipient", ".part").apply { writeBytes(bytes) }
                    val digest = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
                    PreparedPhoto(BackupPhoto(digest, bytes.size.toLong(), "photo.jpg"), file).use { original ->
                        val acceptedOffers = AtomicInteger()
                        val declinedOffers = AtomicInteger()
                        val acceptedLibrary = MemoryLibrary()
                        val declinedLibrary = MemoryLibrary()
                        withPair(context, fingerprint) { senderA, recipientA ->
                            withPair(context, fingerprint) { senderB, recipientB ->
                                val scope = this
                                BackupSession(recipientA, scope, acceptedLibrary, {
                                    acceptedOffers.incrementAndGet()
                                    ReceiveDecision.ACCEPT
                                }, { _, _ -> }, {}).use { a ->
                                    BackupSession(recipientB, scope, declinedLibrary, {
                                        if (declinedOffers.incrementAndGet() == 1) ReceiveDecision.DECLINE else ReceiveDecision.ACCEPT
                                    }, { _, _ -> }, {}).use { b ->
                                        BackupSession(senderA, scope, MemoryLibrary(), { ReceiveDecision.DECLINE }, { _, _ -> }, {}).use { first ->
                                            BackupSession(senderB, scope, MemoryLibrary(), { ReceiveDecision.DECLINE }, { _, _ -> }, {}).use { second ->
                                                listOf(a, b, first, second).forEach { it.start() }
                                                val prepare: (Int, () -> Unit) -> PreparedPhoto = { _, _ -> original.borrow() }
                                                val one = async { first.send(1, prepare) {} }
                                                val two = async { second.send(1, prepare) {} }
                                                assertEquals(1, assertIs<SendResult.Completed>(one.await()).progress.stored)
                                                assertEquals(SendResult.Declined, two.await())
                                                assertContentEquals(bytes, acceptedLibrary.bytes)
                                                assertNull(declinedLibrary.bytes)
                                                assertEquals(1, assertIs<SendResult.Completed>(second.send(1, prepare) {}).progress.stored)
                                                assertContentEquals(bytes, declinedLibrary.bytes)
                                                assertEquals(1, acceptedOffers.get())
                                                assertEquals(2, declinedOffers.get())
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

    @Test
    fun unansweredOfferExpiresWithoutSendingAndOnlyNotifiesTheReceiver() = withTestIdentity { context, fingerprint ->
        runBlocking {
            withTimeout(10_000) {
                withPair(context, fingerprint) { client, server ->
                    val disconnected = CompletableDeferred<Boolean>()
                    val expired = CompletableDeferred<Boolean>()
                    BackupSession(server, this, MemoryLibrary(), { awaitCancellation() }, { _, _ -> error("No consent") },
                        { disconnected.complete(expired.isCompleted) }, { expired.complete(true) }, 100L).use { receiver ->
                        BackupSession(client, this, MemoryLibrary(), { ReceiveDecision.DECLINE }, { _, _ -> }, {},
                            { error("No local review") }).use { sender ->
                            receiver.start()
                            sender.start()
                            assertFailsWith<IOException> { sender.send(1, { _, _ -> error("No consent") }) {} }
                            assertEquals(true, disconnected.await())
                        }
                    }
                }
            }
        }
    }

    private suspend fun withPair(
        context: SSLContext,
        fingerprint: ByteArray,
        use: suspend (LanConnection, LanConnection) -> Unit,
    ) = coroutineScope {
        val loopback = InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1))
        LanHost(context, fingerprint, HostRoute.Lan(loopback)).use { host ->
            withContext(Dispatchers.IO) { host.start() }
            val accepting = async(Dispatchers.IO) { host.accept() }
            LanConnection().use { client ->
                try {
                    val code = requireNotNull(host.invitationCode)
                    withContext(Dispatchers.IO) { client.join(LanInvitation.parse(code), InetSocketAddress(loopback, host.localPort)) }
                    accepting.await().connection.use { server ->
                        assertEquals(host.displayId, LanInvitation.parse(code).displayId)
                        assertEquals(host.displayId, server.displayId)
                        assertEquals(server.displayId, client.displayId)
                        val approving = async(Dispatchers.IO) { server.approve() }
                        withContext(Dispatchers.IO) { client.approve() }
                        approving.await()
                        use(client, server)
                    }
                } finally {
                    host.close()
                }
            }
        }
    }

    private class MemoryLibrary : BackupLibrary {
        @Volatile var bytes: ByteArray? = null
        override fun contains(photo: BackupPhoto): Boolean = false
        override fun store(photo: BackupPhoto, body: (OutputStream) -> Unit): Boolean {
            bytes = java.io.ByteArrayOutputStream().apply(body).toByteArray()
            return true
        }
    }
}
