package com.memolight.android.backup

import java.io.IOException
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.flow.update

/** One application library. Publications queue one catch-up read without invalidating a usable first snapshot. */
internal class LibraryObserver(
    private val versions: Flow<Long>,
    private val read: suspend (force: Boolean) -> LibraryInventory,
) {
    private var loadedRevision: Long? = null
    private val retries = MutableStateFlow(0L)
    private var handledRetry = 0L

    fun retry() = retries.update { it + 1 }

    suspend fun watch(
        receiving: Flow<Boolean>,
        loading: () -> Unit,
        present: (LibraryInventory) -> Unit,
        failed: () -> Unit,
    ) {
        var attempted = false
        combine(versions, receiving, retries, ::Triple).conflate().collect { (revision, busy, retry) ->
            val force = retry != handledRetry
            if (!force && (revision == loadedRevision || (busy && (loadedRevision != null || attempted)))) return@collect
            loading()
            try {
                val inventory = read(force)
                present(inventory)
                loadedRevision = revision
            } catch (_: IOException) {
                failed()
            } catch (_: SecurityException) {
                failed()
            }
            handledRetry = retry
            attempted = true
        }
    }
}
