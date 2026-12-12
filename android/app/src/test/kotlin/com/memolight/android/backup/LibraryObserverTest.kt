package com.memolight.android.backup

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.yield
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue

class LibraryObserverTest {
    @Test
    fun firstReadAndExplicitRetrySurvivePublicationsAndCatchUpAfterReceiving() = runBlocking {
        val version = MutableStateFlow(0L)
        val receiving = MutableStateFlow(true)
        val first = CompletableDeferred<Unit>()
        val resume = CompletableDeferred<Unit>()
        val loads = mutableListOf<Boolean>()
        val results = mutableListOf<Int>()
        val observer = LibraryObserver(version) { force ->
            loads.add(force)
            if (loads.size == 1) {
                first.complete(Unit)
                resume.await()
            }
            LibraryInventory(emptyList(), loads.size)
        }
        fun watch() = launch {
            observer.watch(receiving, {}, { results.add(it.unreadable) }, { error("unexpected") })
        }
        val job = watch()
        withTimeout(3_000) {
            first.await()
            repeat(24) { version.value++; yield() }
            resume.complete(Unit)
            while (results.isEmpty()) yield()
            assertEquals(listOf(1), results)
            observer.retry()
            while (results.size < 2) yield()
            repeat(10) { version.value++; yield() }
            receiving.value = false
            while (results.size < 3) yield()
        }
        job.cancelAndJoin()
        assertEquals(listOf(false, true, false), loads)
        assertEquals(listOf(1, 2, 3), results)
        val reopened = watch()
        repeat(12) { yield() }
        reopened.cancelAndJoin()
        assertEquals(3, loads.size)
    }

    @Test
    fun leavingTheLibraryCancelsWorkWithoutPublishingAFailure() = runBlocking {
        val started = CompletableDeferred<Unit>()
        var cancelled = false
        val observer = LibraryObserver(MutableStateFlow(0L)) {
            started.complete(Unit)
            try { kotlinx.coroutines.awaitCancellation() }
            catch (error: CancellationException) { cancelled = true; throw error }
        }
        val job = launch {
            observer.watch(MutableStateFlow(false), {}, { error("unexpected") }, { error("unexpected") })
        }
        withTimeout(1_000) { started.await() }
        job.cancelAndJoin()
        assertTrue(cancelled)
    }
}
