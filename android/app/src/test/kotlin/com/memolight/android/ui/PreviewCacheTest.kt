package com.memolight.android.ui

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlin.test.Test
import kotlin.test.assertEquals

class PreviewCacheTest {
    @Test
    fun oneDraftAndEightResultsShareAPreviewUntilEviction() = runBlocking {
        val cache = PreviewCache<String, String>(this, capacity = 2)
        val entered = CompletableDeferred<Unit>()
        val ready = CompletableDeferred<Unit>()
        var loads = 0
        val visible = List(9) {
            async { cache.load("lake") { loads++; entered.complete(Unit); ready.await(); "lake" } }
        }
        withTimeout(1_000) { entered.await() }
        visible.first().cancelAndJoin()
        ready.complete(Unit)
        assertEquals(List(8) { "lake" }, visible.drop(1).awaitAll())
        assertEquals("lake", cache.load("lake") { error("unexpected reload") })
        assertEquals(1, loads)
        cache.load("coast") { "coast" }
        cache.load("road") { "road" }
        assertEquals("updated", cache.load("lake") { "updated" })
    }

    @Test
    fun lastSubscriberCancelsAnObsoleteRequest() = runBlocking {
        val cache = PreviewCache<String, String>(this, capacity = 2)
        val entered = CompletableDeferred<Unit>()
        val cancelled = CompletableDeferred<Unit>()
        val request = async {
            cache.load("photo") {
                entered.complete(Unit)
                try { awaitCancellation() } finally { cancelled.complete(Unit) }
            }
        }
        withTimeout(1_000) {
            entered.await()
            request.cancelAndJoin()
            cancelled.await()
        }
        assertEquals("new", cache.load("photo") { "new" })
    }
}
