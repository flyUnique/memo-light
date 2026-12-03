package com.memolight.protocol

import java.io.File
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.async
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class MultiRecipientResourcesTest {
    @Test
    fun `recipients share preparation and close independent readers`() {
        val original = File.createTempFile("shared-photo", ".part").apply { writeText("photo") }
        var prepares = 0
        SharedPhotoSnapshots(2, recipients = 2) { index ->
            prepares++
            if (index == 1) throw PhotoException(PhotoFailure.SOURCE)
            PreparedPhoto(BackupPhoto("a".repeat(64), original.length(), "sample.jpg"), original)
        }.use { snapshots ->
            val first = snapshots.reader()
            val second = snapshots.reader()
            first.acquire(0) {}.use { photo ->
                assertEquals("photo", photo.open().use { it.readBytes().decodeToString() })
            }
            assertTrue(original.exists())
            second.acquire(0) {}.use { photo ->
                assertEquals("photo", photo.open().use { it.readBytes().decodeToString() })
            }
            assertFalse(original.exists())
            listOf(first, second).forEach { reader ->
                assertEquals(PhotoFailure.SOURCE, assertFailsWith<PhotoException> { reader.acquire(1) {} }.failure)
                reader.close()
            }
            assertEquals(2, prepares)
        }
    }

    @Test
    fun `an untouched recipient retiring releases a snapshot already consumed by the other`() {
        val original = File.createTempFile("shared-photo", ".part").apply { writeText("photo") }
        SharedPhotoSnapshots(1, recipients = 2) {
            PreparedPhoto(BackupPhoto("a".repeat(64), original.length(), "sample.jpg"), original)
        }.use { snapshots ->
            val first = snapshots.reader()
            val declined = snapshots.reader()
            first.acquire(0) {}.close()
            assertTrue(original.exists())
            declined.close()
            assertFalse(original.exists())
        }
    }

    @Test
    fun `transfer slots allow two peers and only one Bluetooth peer`() {
        val slots = TransferSlots()
        assertNotNull(slots.tryReserve(PairingChannel.BLUETOOTH)).use {
            assertNull(slots.tryReserve(PairingChannel.BLUETOOTH))
            assertNotNull(slots.tryReserve(PairingChannel.LAN)).use {
                assertNull(slots.tryReserve(PairingChannel.RELAY))
            }
        }
        assertNotNull(slots.tryReserve(PairingChannel.BLUETOOTH)).close()
    }

    @Test
    fun `disconnect releases a transfer slot while obsolete preparation still unwinds`() = runBlocking {
        val slots = TransferSlots()
        val held = slots.reserve(PairingChannel.BLUETOOTH)
        val network = assertNotNull(slots.tryReserve(PairingChannel.LAN))
        val finishPreparing = CompletableDeferred<Unit>()
        val obsolete = launch(start = CoroutineStart.UNDISPATCHED) {
            try { withContext(NonCancellable) { finishPreparing.await() } }
            finally { held.close() }
        }
        try {
            val next = async(start = CoroutineStart.UNDISPATCHED) { slots.reserve(PairingChannel.BLUETOOTH) }
            assertFalse(next.isCompleted)
            obsolete.cancel()
            held.close()
            withTimeout(1_000) { next.await() }.use {
                assertFalse(obsolete.isCompleted)
                finishPreparing.complete(Unit)
                obsolete.join()
                assertNull(slots.tryReserve(PairingChannel.RELAY))
            }
        } finally {
            finishPreparing.complete(Unit)
            held.close()
            network.close()
        }
    }

}
