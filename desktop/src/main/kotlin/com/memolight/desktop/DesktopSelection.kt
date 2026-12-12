package com.memolight.desktop

import com.memolight.desktop.storage.DesktopLibrary
import com.memolight.desktop.storage.fileVersion
import com.memolight.protocol.PhotoException
import com.memolight.protocol.PhotoFailure
import com.memolight.protocol.SharedPhotoSnapshots
import java.nio.file.Path

private const val WEB_FILE_LIMIT = 500
private const val WEB_BYTE_LIMIT = 128L * 1024 * 1024

/** Created on an I/O worker. Results retain the original references, never an open snapshot. */
internal class DesktopSelection(paths: List<Path>, library: DesktopLibrary) {
    val files = paths.distinct()
    private val versions = files.map(Path::fileVersion)
    // The browser checks capacity after deduplication. A large selection is a warning, never a veto.
    val mayExceedWebLimit = files.size > WEB_FILE_LIMIT ||
        versions.sumOf { it?.size?.coerceAtMost(WEB_BYTE_LIMIT + 1) ?: 0L } > WEB_BYTE_LIMIT
    private var submitted = false
    val needsReview: Boolean get() = submitted && snapshots.hasUnprepared
    private val snapshots = SharedPhotoSnapshots(files.size) { index, checkActive ->
        val file = files[index]
        val selected = versions[index] ?: throw PhotoException(PhotoFailure.SOURCE)
        val current = file.fileVersion() ?: throw PhotoException(PhotoFailure.SOURCE)
        if (current != selected) throw PhotoException(PhotoFailure.CHANGED)
        library.prepare(file, checkActive).also {
            if (file.fileVersion() != selected) {
                it.close()
                throw PhotoException(PhotoFailure.CHANGED)
            }
        }
    }

    fun prepare(index: Int, checkActive: () -> Unit) = snapshots.acquire(index, checkActive)

    fun version(index: Int) = versions[index]

    fun markSubmitted() {
        submitted = true
    }
}
