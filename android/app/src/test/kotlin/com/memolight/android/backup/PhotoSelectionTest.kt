package com.memolight.android.backup

import com.memolight.protocol.PhotoException
import com.memolight.protocol.PhotoFailure
import com.memolight.protocol.TransferSlots
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import com.memolight.protocol.PairingChannel
import java.io.ByteArrayInputStream
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.util.Base64
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class PhotoSelectionTest {
    @Test
    fun pngValidationUsesTheBytesEvenWhenTheProviderReturnsOneByteAtATime() {
        val cache = kotlin.io.path.createTempDirectory("png").toFile()
        val png = Base64.getDecoder().decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAC0lEQVR4nGNgAAIAAAUAAXpeqz8AAAAASUVORK5CYII=")
        fun prepare(bytes: ByteArray) = stageOriginal(cache, "original.jpg", object : ByteArrayInputStream(bytes) {
            override fun read(target: ByteArray, off: Int, len: Int) = super.read(target, off, minOf(len, 1))
        }, {})
        try {
            prepare(png).use { snapshot -> assertContentEquals(png, snapshot.open().use { it.readBytes() }) }
            val end = png.copyOfRange(png.size - 12, png.size)
            for (bytes in listOf(png + end, png + "extra".toByteArray(), png.copyOf(33) + end, png.copyOf(png.size - 1))) {
                assertEquals(PhotoFailure.UNSUPPORTED, assertFailsWith<PhotoException> { prepare(bytes).close() }.failure)
                assertTrue(cache.listFiles().orEmpty().isEmpty())
            }
        } finally {
            cache.deleteRecursively()
        }
    }

    @Test
    fun disconnectingOneSenderAdmitsTheThirdWithoutWaitingForTheOldRead() = runBlocking {
        val slots = TransferSlots()
        val senders = List(3) { PhotoSender() }
        val release = CompletableDeferred<Unit>()
        val admitted = CompletableDeferred<Unit>()
        val jobs = senders.mapIndexed { index, sender ->
            val transfer = sender.enqueue()
            launch(start = CoroutineStart.UNDISPATCHED) {
                val channel = if (index == 1) PairingChannel.LAN else PairingChannel.BLUETOOTH
                transfer.run(slots, channel) {
                    if (index == 2) admitted.complete(Unit)
                    withContext(NonCancellable) { release.await() }
                }
            }
        }
        try {
            assertFalse(admitted.isCompleted)
            senders[0].cancel()
            senders[0].cancel()
            withTimeout(1_000) { admitted.await() }
            assertFalse(jobs[0].isCompleted)
            assertEquals(null, slots.tryReserve(PairingChannel.LAN))
        } finally {
            release.complete(Unit)
            jobs.forEach { it.join() }
        }
        checkNotNull(slots.tryReserve(PairingChannel.BLUETOOTH)).close()
    }

    @Test
    fun changingBytesAtTheSameReferenceRequiresNewSelection() {
        val dir = kotlin.io.path.createTempDirectory("selection").toFile()
        try {
            val selection = SelectedPhotos(1) { error("synthetic provider") }
            fun read(photos: SelectedPhotos, byte: Int) = photos.snapshots.acquire(0, {}) { _, check ->
                stageOriginal(dir, "sample.jpg", ByteArrayInputStream(byteArrayOf(byte.toByte())), check)
            }
            assertFalse(selection.requiresReview)
            selection.submitted = true
            assertTrue(selection.requiresReview) // declined before the first read
            val first = read(selection, 1)
            val digest = first.photo.digest
            first.close()
            assertTrue(dir.listFiles().orEmpty().isEmpty())
            assertFalse(selection.requiresReview)
            read(selection, 1).use { assertEquals(digest, it.photo.digest) }
            assertEquals(PhotoFailure.CHANGED, assertFailsWith<PhotoException> { read(selection, 2) }.failure)
            assertTrue(dir.listFiles().orEmpty().isEmpty())
            read(SelectedPhotos(1) { error("unused") }, 2).use { assertTrue(it.photo.digest != digest) }
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun readingAndStagingFailuresAreDistinctAndReleaseTheSource() {
        val dir = kotlin.io.path.createTempDirectory("scratch").toFile()
        var closed = false
        val bad = object : InputStream() {
            override fun read(): Int = throw IOException()
            override fun close() { closed = true }
        }
        try {
            assertEquals(PhotoFailure.SOURCE, assertFailsWith<PhotoException> { stageOriginal(dir, "a", bad, {}) }.failure)
            assertTrue(closed)
            closed = false
            assertEquals(PhotoFailure.STAGING, assertFailsWith<PhotoException> {
                stageOriginal(File(dir, "missing"), "a", bad, {})
            }.failure)
            assertTrue(closed)
            assertEquals(PhotoFailure.STAGING, assertFailsWith<PhotoException> {
                stageOriginal(dir, "a", ByteArrayInputStream(byteArrayOf(1)), {}) {
                    object : OutputStream() { override fun write(b: Int) = throw IOException() }
                }
            }.failure)
            assertTrue(dir.listFiles().orEmpty().isEmpty())
        } finally {
            dir.deleteRecursively()
        }
    }

    @Test
    fun addAndRestoreShareTheSamePairingCapacity() {
        val fixture = checkNotNull(javaClass.getResourceAsStream("/device-actions.csv"))
        fixture.bufferedReader().useLines { rows ->
            rows.drop(1).forEach { row ->
                val (count, pairing, review, sending, expected) = row.split(',')
                val state = BackupUiState(
                    connection = if (pairing.toBoolean()) ConnectionPhase.CONFIRM else ConnectionPhase.READY,
                    devices = List(count.toInt()) { i ->
                        PairedDevice(i, PairingChannel.LAN, outgoing = if (sending.toBoolean() && i == 0) OutgoingPhase.SENDING else null)
                    },
                    incoming = if (review.toBoolean()) IncomingOffer(count.toInt() - 1, 1) else null,
                )
                assertEquals(expected.toBoolean(), state.canAddDevice, row)
            }
        }
    }
}
