package com.memolight.protocol

import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class BatchStateTest {
    @Test
    fun onlyTheExplicitNumericCommitWindowOptsIn() {
        assertEquals(1, Control.decode("""{"ready":{"requiresBatch":true}}""").negotiatedCommitWindow())
        for (field in listOf("null", "true", "0", "1", "2", "5", "4.0", "\"4\"", "[]", "{}")) {
            assertEquals(1, Control.decode("""{"ready":{"commitWindow":$field}}""").negotiatedCommitWindow())
        }
        assertEquals(4, Control.decode("""{"ready":{"commitWindow":4}}""").negotiatedCommitWindow())
    }

    @Test
    fun unconfirmedItemsTakePriorityOverFailureAndDeduplication() {
        assertEquals(BatchOutcome.INCOMPLETE, BatchProgress(2, failed = 1).classification)
        assertEquals(BatchOutcome.FAILED, BatchProgress(2, failed = 2).classification)
        assertEquals(BatchOutcome.PARTIAL, BatchProgress(2, skipped = 1, failed = 1).classification)
        assertEquals(BatchOutcome.DUPLICATE, BatchProgress(2, skipped = 2).classification)
        assertEquals(BatchOutcome.COMPLETED, BatchProgress(2, stored = 1, skipped = 1).classification)
    }

    @Test
    fun cancelledProviderDoesNotBlockAnotherReaderOrPublishItsLateSnapshot() = runBlocking {
        val files = kotlin.io.path.createTempDirectory("sharing").toFile()
        val entered = CountDownLatch(1)
        val release = CountDownLatch(1)
        val snapshots = SharedPhotoSnapshots(1)
        fun make(name: String): PreparedPhoto {
            val original = File(files, name).apply { writeText(name) }
            return PreparedPhoto(BackupPhoto("a".repeat(64), original.length(), name), original)
        }
        val obsolete = async(Dispatchers.IO) {
            val context = currentCoroutineContext()
            snapshots.acquire(0, context::ensureActive) { _, _ ->
                entered.countDown()
                check(release.await(5, TimeUnit.SECONDS))
                make("old")
            }.close()
        }
        try {
            assertTrue(entered.await(2, TimeUnit.SECONDS))
            assertTrue(snapshots.hasUnprepared)
            obsolete.cancel()
            val next = async(Dispatchers.IO) {
                snapshots.acquire(0, {}) { _, _ -> make("new") }.use { it.photo.displayName }
            }
            assertEquals("new", withTimeout(2_000) { next.await() })
            assertFalse(snapshots.hasUnprepared)
            assertTrue(snapshots.hasPrepared(0))
            release.countDown()
            obsolete.cancelAndJoin()
            assertTrue(files.listFiles().orEmpty().isEmpty())
        } finally {
            release.countDown()
            obsolete.cancelAndJoin()
            files.deleteRecursively()
        }
        Unit
    }
}
