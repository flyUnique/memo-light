package com.memolight.android.ui

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.async

/** Access on the UI dispatcher. A request lives only while at least one visible item needs it. */
internal class PreviewCache<K : Any, V : Any>(private val scope: CoroutineScope, private val capacity: Int) {
    private class Request<V>(val task: Deferred<V>, var clients: Int = 0)
    private val entries = LinkedHashMap<K, V>(capacity, 0.75f, true)
    private val pending = mutableMapOf<K, Request<V>>()

    suspend fun load(key: K, read: suspend () -> V): V {
        entries[key]?.let { return it }
        val request = pending.getOrPut(key) { Request(scope.async(start = CoroutineStart.LAZY) { read() }) }
        request.clients++
        try {
            val value = request.task.await()
            entries[key] = value
            if (entries.size > capacity) entries.remove(entries.keys.first())
            return value
        } finally {
            if (--request.clients == 0) {
                pending.remove(key)
                request.task.cancel()
            }
        }
    }
}
