package com.memolight.protocol

import java.io.Closeable
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.util.concurrent.atomic.AtomicBoolean
import java.io.OutputStream
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

data class BackupPhoto(val digest: String, val byteCount: Long, val displayName: String) {
    init {
        require(digest.length == 64 && digest.all { it in '0'..'9' || it in 'a'..'f' })
        require(byteCount > 0)
        require(displayName.isNotEmpty() && displayName.encodeToByteArray().size <= 1024)
    }

    internal fun json() = JsonObject(
        mapOf("digest" to JsonPrimitive(digest), "byteCount" to JsonPrimitive(byteCount), "displayName" to JsonPrimitive(displayName)),
    )

    internal companion object {
        fun decode(message: Control): BackupPhoto {
            val photo = message.fields["photo"] as? JsonObject ?: throw ProtocolException()
            val fields = Control.of("photo", *photo.entries.map { it.key to it.value }.toTypedArray())
            return try {
                BackupPhoto(fields.string("digest"), fields.long("byteCount"), fields.string("displayName"))
            } catch (_: IllegalArgumentException) {
                throw ProtocolException()
            }
        }
    }
}

/** The sender owns one immutable, temporary snapshot until its transfer or probe finishes. */
class PreparedPhoto private constructor(
    val photo: BackupPhoto,
    private val snapshot: File,
    private val release: () -> Unit,
) : Closeable {
    private val closed = AtomicBoolean()

    constructor(photo: BackupPhoto, snapshot: File) : this(photo, snapshot, { snapshot.delete() })

    fun open(): InputStream = snapshot.inputStream()

    /** The owner keeps the snapshot open until the borrowed copy closes and invokes [onClose]. */
    fun borrow(onClose: () -> Unit = {}): PreparedPhoto = PreparedPhoto(photo, snapshot, onClose)

    override fun close() {
        if (closed.compareAndSet(false, true)) release()
    }
}

enum class PhotoFailure(private val code: String? = null) {
    INTEGRITY("integrity"),
    UNSUPPORTED("unsupportedFormat"),
    CORRUPT("corruptBackup"),
    SOURCE("sourceUnavailable"),
    STORAGE("storage"),
    LIBRARY("incompatibleLibrary"),
    REJECTED("rejected"),
    // Preparation details remain local. A v3 receiver only knows the sender could not supply an item.
    STAGING,
    CHANGED;

    internal val wireCode: String get() = code ?: checkNotNull(SOURCE.code)

    internal companion object {
        fun fromReply(reply: Control): PhotoFailure {
            val failure = reply.fields["failure"] as? JsonObject ?: throw ProtocolException()
            val code = (failure["code"] as? JsonPrimitive)?.content ?: throw ProtocolException()
            return entries.firstOrNull { it.code == code } ?: REJECTED
        }
    }
}
class PhotoException(val failure: PhotoFailure) : IOException(failure.name)

/** The library decides duplicates from verified originals. [store] consumes the body once. */
interface BackupLibrary {
    fun contains(photo: BackupPhoto): Boolean
    fun store(photo: BackupPhoto, body: (OutputStream) -> Unit): Boolean
}

enum class PhotoStage { PREPARING, CHECKING, TRANSFERRING, FINALIZING }

/** Classification of a terminal item tally. A missing final batch receipt still takes priority in the UI. */
enum class BatchOutcome { INCOMPLETE, FAILED, PARTIAL, DUPLICATE, COMPLETED }

data class BatchProgress(
    val total: Int,
    val stored: Int = 0,
    val skipped: Int = 0,
    val failed: Int = 0,
    val stage: PhotoStage? = null,
    val bytes: Long = 0,
    val byteCount: Long = 0,
    val failures: Set<PhotoFailure> = emptySet(),
    /** Zero-based positions in the sender's selection. Never transmitted to a receiver. */
    val failedIndices: List<Int> = emptyList(),
) {
    val completed: Int get() = stored + skipped + failed
    val classification: BatchOutcome get() = when {
        completed < total -> BatchOutcome.INCOMPLETE
        failed == total -> BatchOutcome.FAILED
        failed > 0 -> BatchOutcome.PARTIAL
        skipped == total -> BatchOutcome.DUPLICATE
        else -> BatchOutcome.COMPLETED
    }
}
