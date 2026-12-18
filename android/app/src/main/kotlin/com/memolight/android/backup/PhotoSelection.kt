package com.memolight.android.backup

import android.content.ContentResolver
import android.net.Uri
import android.os.CancellationSignal
import android.os.OperationCanceledException
import android.provider.OpenableColumns
import com.memolight.protocol.BackupPhoto
import com.memolight.protocol.PHOTO_CHUNK_SIZE
import com.memolight.protocol.OutgoingTransfer
import com.memolight.protocol.PhotoException
import com.memolight.protocol.PhotoFailure
import com.memolight.protocol.PngValidator
import com.memolight.protocol.PreparedPhoto
import com.memolight.protocol.SharedPhotoSnapshots
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.security.DigestOutputStream
import java.security.MessageDigest
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

/** One picker selection, including references and verified descriptors, never original bytes. */
internal class SelectedPhotos(val count: Int, val uriAt: (Int) -> Uri) {
    val previewId = Any()
    val snapshots = SharedPhotoSnapshots(count)
    var submitted = false
    val requiresReview: Boolean get() = submitted && snapshots.hasUnprepared
}

/** Per connection. Invalidate on the UI thread before closing a blocking provider on an I/O worker. */
internal class PhotoSender {
    var current: OutgoingTransfer? = null
        private set
    private var reading: PhotoRead? = null

    fun enqueue(): OutgoingTransfer {
        check(current == null)
        return OutgoingTransfer().also { current = it }
    }

    fun startRead() = PhotoRead().also { reading = it }

    fun complete(attempt: OutgoingTransfer) {
        if (current !== attempt) return
        current = null
        reading = null
    }

    fun cancel() {
        val previous = current
        current = null
        previous?.cancel()
    }

    fun closeRead() = reading?.cancel()
}

/** The protocol prepares one group at a time per sender. Cancel on an I/O worker at disconnect. */
internal class PhotoRead {
    private val signal = CancellationSignal()
    private val input = AtomicReference<InputStream?>()

    fun cancel() {
        try {
            signal.cancel()
        } finally {
            try { input.getAndSet(null)?.close() } catch (_: IOException) { /* Already closing. */ }
        }
    }

    fun prepare(resolver: ContentResolver, uri: Uri, cache: File, checkActive: () -> Unit): PreparedPhoto {
        // A slow provider can outlive its cancelled sender. Bound old and current reads together.
        while (!readers.tryAcquire(50, TimeUnit.MILLISECONDS)) checkActive()
        try {
            checkActive()
            val name = resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null, signal)?.use {
                if (it.moveToFirst()) it.getString(0) else null
            }?.takeIf { it.isNotEmpty() && it.encodeToByteArray().size <= 1024 } ?: "照片"
            checkActive()
            val descriptor = resolver.openAssetFileDescriptor(uri, "r", signal) ?: throw IOException()
            val stream = try { descriptor.createInputStream() } catch (error: Exception) {
                descriptor.close()
                throw error
            }
            input.set(stream)
            return stageOriginal(cache, name, stream, checkActive)
        } catch (error: PhotoException) {
            throw error
        } catch (_: OperationCanceledException) {
            checkActive()
            throw PhotoException(PhotoFailure.SOURCE)
        } catch (_: IOException) {
            throw PhotoException(PhotoFailure.SOURCE)
        } catch (_: SecurityException) {
            throw PhotoException(PhotoFailure.SOURCE)
        } catch (_: IllegalArgumentException) {
            throw PhotoException(PhotoFailure.SOURCE)
        } finally {
            input.set(null)
            readers.release()
        }
    }

    private companion object {
        val readers = Semaphore(4, true)
    }
}

/** Consumes and closes the original. Only the returned handle owns the staged file. */
internal fun stageOriginal(
    cache: File,
    name: String,
    source: InputStream,
    checkActive: () -> Unit,
    output: (File) -> OutputStream = File::outputStream,
): PreparedPhoto {
    var pending: File? = null
    try {
        val prepared = source.use { input ->
            checkActive()
            val hash = MessageDigest.getInstance("SHA-256")
            val snapshot = File.createTempFile("original-", ".part", cache)
            pending = snapshot
            val length = DigestOutputStream(output(snapshot), hash).use { out ->
                val bytes = ByteArray(PHOTO_CHUNK_SIZE)
                val png = PngValidator()
                var count = 0L
                while (true) {
                    checkActive()
                    val read = try { input.read(bytes) }
                    catch (_: IOException) { throw PhotoException(PhotoFailure.SOURCE) }
                    catch (_: SecurityException) { throw PhotoException(PhotoFailure.SOURCE) }
                    if (read < 0) break
                    if (read == 0) throw PhotoException(PhotoFailure.SOURCE)
                    png.update(bytes, read)
                    out.write(bytes, 0, read)
                    count += read
                }
                png.finish()
                count
            }
            if (length <= 0) throw PhotoException(PhotoFailure.SOURCE)
            val digest = hash.digest().joinToString("") { "%02x".format(it.toInt() and 0xff) }
            PreparedPhoto(BackupPhoto(digest, length, name), snapshot)
        }
        pending = null
        return prepared
    } catch (error: PhotoException) {
        throw error
    } catch (_: IOException) {
        throw PhotoException(PhotoFailure.STAGING)
    } catch (_: SecurityException) {
        throw PhotoException(PhotoFailure.STAGING)
    } finally {
        pending?.delete()
    }
}
