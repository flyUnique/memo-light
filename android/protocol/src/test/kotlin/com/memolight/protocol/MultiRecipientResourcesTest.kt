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
    fun `overlapping recipients share preparation until both borrows close`() {
        val original = File.createTempFile("shared-photo", ".part").apply { writeText("photo") }
        var prepares = 0
        val snapshots = SharedPhotoSnapshots(2) { index, _ ->
            prepares++
            if (index == 1) throw PhotoException(PhotoFailure.SOURCE)
            PreparedPhoto(BackupPhoto("a".repeat(64), original.length(), "sample.jpg"), original)
        }
        try {
            snapshots.acquire(0) {}.use { photo ->
                assertEquals("photo", photo.open().use { it.readBytes().decodeToString() })
                snapshots.acquire(0) {}.use { other ->
                    assertEquals("photo", other.open().use { it.readBytes().decodeToString() })
                }
                assertTrue(original.exists())
            }
            assertFalse(original.exists())
            repeat(2) { assertEquals(PhotoFailure.SOURCE, assertFailsWith<PhotoException> { snapshots.acquire(1) {} }.failure) }
            assertEquals(3, prepares)
        } finally {
            original.delete()
        }
    }

    @Test
    fun `lagging and queued recipients do not retain consumed snapshots`() {
        val staging = kotlin.io.path.createTempDirectory("shared-photos").toFile()
        var prepares = 0
        var peak = 0L
        try {
            val snapshots = SharedPhotoSnapshots(24) { index, _ ->
                val original = File.createTempFile("shared-photo", ".part", staging)
                original.outputStream().use { it.write(ByteArray(1024 * 1024)) }
                prepares++
                peak = maxOf(peak, staging.listFiles().orEmpty().sumOf(File::length))
                PreparedPhoto(BackupPhoto("a".repeat(64), original.length(), "sample-$index.jpg"), original)
            }
            // One recipient stalls on the first photo while another completes its batch.
            snapshots.acquire(0) {}.use {
                repeat(24) { snapshots.acquire(it) {}.close() }
                assertEquals(1024L * 1024L, staging.listFiles().orEmpty().sumOf(File::length))
                assertEquals(24, prepares)
            }
            assertEquals(0, staging.listFiles().orEmpty().size)
            // The third recipient only starts after the first two release their slots.
            repeat(24) { snapshots.acquire(it) {}.close() }
            assertEquals(48, prepares)
            assertEquals(2L * 1024 * 1024, peak)
            assertEquals(0, staging.listFiles().orEmpty().size)
        } finally {
            staging.deleteRecursively()
        }
    }

    @Test
    fun `a changed original cannot be sent to a late recipient in the same batch`() {
        val staging = kotlin.io.path.createTempDirectory("changed-photo").toFile()
        var digest = "a".repeat(64)
        val snapshots = SharedPhotoSnapshots(1) { _, _ ->
            val file = File.createTempFile("shared-photo", ".part", staging).apply { writeText("photo") }
            PreparedPhoto(BackupPhoto(digest, file.length(), "photo.jpg"), file)
        }
        try {
            snapshots.acquire(0) {}.close()
            digest = "b".repeat(64)
            assertEquals(PhotoFailure.CHANGED, assertFailsWith<PhotoException> { snapshots.acquire(0) {} }.failure)
            assertEquals(0, staging.listFiles().orEmpty().size)
        } finally {
            staging.deleteRecursively()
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
        val transfer = OutgoingTransfer()
        val network = assertNotNull(slots.tryReserve(PairingChannel.LAN))
        val finishPreparing = CompletableDeferred<Unit>()
        val obsolete = launch(start = CoroutineStart.UNDISPATCHED) {
            transfer.run(slots, PairingChannel.BLUETOOTH) {
                withContext(NonCancellable) { finishPreparing.await() }
            }
        }
        try {
            val next = async(start = CoroutineStart.UNDISPATCHED) { slots.reserve(PairingChannel.BLUETOOTH) }
            assertFalse(next.isCompleted)
            transfer.cancel()
            transfer.cancel()
            withTimeout(1_000) { next.await() }.use {
                assertFalse(obsolete.isCompleted)
                finishPreparing.complete(Unit)
                obsolete.join()
                assertNull(slots.tryReserve(PairingChannel.RELAY))
            }
        } finally {
            finishPreparing.complete(Unit)
            transfer.cancel()
            network.close()
        }
    }

}
