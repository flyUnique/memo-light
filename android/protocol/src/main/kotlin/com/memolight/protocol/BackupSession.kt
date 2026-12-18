package com.memolight.protocol

import java.io.Closeable
import java.io.IOException
import java.io.OutputStream
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonPrimitive

const val BATCH_REVIEW_TIMEOUT_MS = 90_000L

internal const val MAX_COMMIT_WINDOW = 4
internal const val BODY_WINDOW_BYTES = 192 * 1024
private const val SMALL_PHOTO_BYTES = 56L * 1024
private const val PHOTO_GROUP_SIZE = 4
private const val PHOTO_GROUP_BYTES = 8L * 1024 * 1024

sealed interface SendResult {
    data class Completed(val progress: BatchProgress) : SendResult
    data object Declined : SendResult
    data object Busy : SendResult
}

/** Local consent or transfer capacity for a newly offered batch. */
enum class ReceiveDecision { ACCEPT, DECLINE, BUSY }

/** Bidirectional backup on an approved connection. The caller supplies explicit per-batch consent. */
class BackupSession internal constructor(
    private val connection: LanConnection,
    private val scope: CoroutineScope,
    private val library: BackupLibrary,
    private val onOffer: suspend (Int) -> ReceiveDecision,
    private val onReceive: (BatchProgress, Boolean) -> Unit,
    private val onDisconnected: () -> Unit,
    private val onReviewTimeout: () -> Unit,
    private val reviewTimeoutMs: Long,
) : Closeable {
    constructor(
        connection: LanConnection,
        scope: CoroutineScope,
        library: BackupLibrary,
        onOffer: suspend (Int) -> ReceiveDecision,
        onReceive: (BatchProgress, Boolean) -> Unit,
        onDisconnected: () -> Unit,
    ) : this(connection, scope, library, onOffer, onReceive, onDisconnected, {})

    /** A local review deadline expires before the ordinary disconnection callback. */
    constructor(
        connection: LanConnection,
        scope: CoroutineScope,
        library: BackupLibrary,
        onOffer: suspend (Int) -> ReceiveDecision,
        onReceive: (BatchProgress, Boolean) -> Unit,
        onDisconnected: () -> Unit,
        onReviewTimeout: () -> Unit,
    ) : this(connection, scope, library, onOffer, onReceive, onDisconnected, onReviewTimeout, BATCH_REVIEW_TIMEOUT_MS)

    private enum class Phase { IDLE, OFFERING, SENDING, REVIEWING, RECEIVING, CLOSED }
    private enum class Request { OFFER, PROBE, BODY, COMMIT, FINISH }

    private class Pending(val id: String, val request: Request, val offset: Long = 0) {
        val reply = CompletableDeferred<Control>()
        var outcome: Result<Boolean>? = null
        var bodySent: Boolean? = null
    }

    private val lock = Any()
    private val wire = connection.wire
    private var phase = Phase.IDLE
    private val pending = ArrayDeque<Pending>()
    private var receiving: BatchProgress? = null
    private var review: Job? = null
    private var reader: Job? = null

    fun start() = synchronized(lock) {
        check(reader == null && phase != Phase.CLOSED)
        reader = scope.launch(Dispatchers.IO) {
            try {
                while (true) {
                    currentCoroutineContext().ensureActive()
                    handle(wire.control())
                }
            } catch (_: IOException) {
                // A partial frame or a transport failure belongs to this connection.
            } finally {
                if (closeSession()) onDisconnected()
            }
        }
    }

    /** Prepares photos in selection order on an I/O worker after consent. The session owns each returned snapshot. */
    suspend fun send(
        count: Int,
        prepare: (Int, () -> Unit) -> PreparedPhoto,
        onProgress: (BatchProgress) -> Unit,
    ): SendResult = withContext(Dispatchers.IO) {
        require(count > 0)
        try {
            val offered = synchronized(lock) {
                if (phase != Phase.IDLE) return@withContext SendResult.Busy
                phase = Phase.OFFERING
                begin(Request.OFFER, "offerBatch", "total" to JsonPrimitive(count))
            }
            val decision = awaitReply(offered, 100_000)
            if (decision.name == "batchBusy") return@withContext SendResult.Busy
            if (!decision.boolean("accepted")) return@withContext SendResult.Declined
            val progress = transferGroups(count, prepare, onProgress)
            val finish = synchronized(lock) { begin(Request.FINISH, "finishBatch", "failed" to JsonPrimitive(progress.failed)) }
            awaitReply(finish)
            SendResult.Completed(progress)
        } catch (error: Exception) {
            disconnect()
            throw error
        }
    }

    private suspend fun transferGroups(
        count: Int,
        prepare: (Int, () -> Unit) -> PreparedPhoto,
        onProgress: (BatchProgress) -> Unit,
    ): BatchProgress = coroutineScope {
        // A rendezvous lets the worker prepare one upcoming group while the current group sends.
        val groups = Channel<List<Result<PreparedPhoto>>>(onUndeliveredElement = { it.closePhotos() })
        val preparing = launch {
            var index = 0
            while (index < count) {
                val group = prepareGroup(index, count, prepare)
                index += group.size
                groups.send(group)
            }
        }
        preparing.invokeOnCompletion { groups.close(it) }

        try {
            var progress = BatchProgress(count)
            onProgress(progress)
            while (progress.completed < count) {
                onProgress(progress.copy(stage = PhotoStage.PREPARING))
                val group = groups.receive()
                try {
                    progress = sendGroup(group, progress, onProgress)
                } finally {
                    group.closePhotos()
                }
            }
            progress
        } finally {
            preparing.cancel()
            groups.cancel()
        }
    }

    private suspend fun prepareGroup(
        start: Int,
        count: Int,
        prepare: (Int, () -> Unit) -> PreparedPhoto,
    ): List<Result<PreparedPhoto>> {
        val context = currentCoroutineContext()
        val group = ArrayList<Result<PreparedPhoto>>(PHOTO_GROUP_SIZE)
        var bytes = 0L
        try {
            while (group.size < minOf(PHOTO_GROUP_SIZE, count - start) && bytes < PHOTO_GROUP_BYTES) {
                context.ensureActive()
                try {
                    val prepared = prepare(start + group.size, context::ensureActive)
                    group.add(Result.success(prepared))
                    bytes += minOf(prepared.photo.byteCount, PHOTO_GROUP_BYTES)
                } catch (error: PhotoException) {
                    group.add(Result.failure(error))
                }
            }
            return group
        } catch (error: Throwable) {
            group.closePhotos()
            throw error
        }
    }

    private fun List<Result<PreparedPhoto>>.closePhotos() = forEach { it.getOrNull()?.close() }

    private suspend fun sendGroup(
        group: List<Result<PreparedPhoto>>,
        initial: BatchProgress,
        onProgress: (BatchProgress) -> Unit,
    ): BatchProgress {
        var progress = initial
        if (group.any { it.isSuccess }) onProgress(progress.copy(stage = PhotoStage.CHECKING))
        val context = currentCoroutineContext()
        val digests = mutableSetOf<String>()
        val probes = arrayOfNulls<Pending>(group.size)
        val commits = arrayOfNulls<Pending>(group.size)
        var processed = 0
        try {
            group.forEachIndexed { index, item ->
                context.ensureActive()
                probes[index] = item.getOrNull()?.photo?.takeIf { digests.add(it.digest) }?.let(::beginProbe)
            }
            probes.forEach { probe -> probe?.let { awaitReply(it) } }
            for ((index, item) in group.withIndex()) {
                context.ensureActive()
                try {
                    item.getOrThrow().use { prepared ->
                        // Probe repeated digests after the preceding item has finished storing.
                        val operation = probes[index] ?: run {
                            onProgress(progress.copy(stage = PhotoStage.CHECKING))
                            beginProbe(prepared.photo).also {
                                probes[index] = it
                                awaitReply(it)
                            }
                        }
                        val duplicate = requireNotNull(operation.outcome).getOrThrow()
                        if (duplicate) {
                            progress = progress.copy(skipped = progress.skipped + 1)
                        } else {
                            if (commits[index] == null) {
                                issueCommits(index, group, probes, commits, progress, onProgress)
                            }
                            val commit = requireNotNull(commits[index])
                            awaitReply(commit)
                            progress = progress.confirmCommit(requireNotNull(commit.outcome).getOrThrow())
                        }
                    }
                } catch (error: PhotoException) {
                    progress = progress.withFailure(error.failure, initial.completed + index)
                }
                processed = index + 1
                onProgress(progress)
            }
        } finally {
            // The reader can validate a receipt even if cancellation prevents the sender from awaiting it.
            val confirmed = synchronized(lock) { probes.indices.map { (commits[it] ?: probes[it])?.outcome } }
            val before = progress
            for (index in processed until confirmed.size) {
                val outcome = confirmed[index] ?: continue
                val failure = outcome.exceptionOrNull() as? PhotoException
                progress = when {
                    failure != null -> progress.withFailure(failure.failure, initial.completed + index)
                    commits[index] != null -> progress.confirmCommit(outcome.getOrThrow())
                    outcome.getOrNull() == true -> progress.copy(skipped = progress.skipped + 1)
                    else -> progress
                }
            }
            if (progress != before) onProgress(progress)
        }
        return progress
    }

    private fun BatchProgress.confirmCommit(storedNow: Boolean): BatchProgress =
        if (storedNow) copy(stored = stored + 1) else copy(skipped = skipped + 1)

    private fun BatchProgress.withFailure(failure: PhotoFailure, index: Int): BatchProgress =
        copy(
            failed = failed + 1,
            failures = if (failure in failures) failures else failures + failure,
            failedIndices = FailedIndices.append(failedIndices, index),
        )

    private fun beginProbe(photo: BackupPhoto): Pending =
        synchronized(lock) { begin(Request.PROBE, "probe", "photo" to photo.json()) }

    private fun probeResult(reply: Control): Result<Boolean> {
        if (reply.name == "itemError") return Result.failure(PhotoException(PhotoFailure.fromReply(reply)))
        return Result.success(when (reply.string("result")) {
            "alreadyPresent" -> true
            "missing" -> false
            else -> throw ProtocolException()
        })
    }

    // Only consecutive, already-probed misses may share a window. A repeated digest
    // waits until its preceding commit has been acknowledged before probing again.
    private suspend fun issueCommits(
        start: Int,
        group: List<Result<PreparedPhoto>>,
        probes: Array<Pending?>,
        commits: Array<Pending?>,
        progress: BatchProgress,
        onProgress: (BatchProgress) -> Unit,
    ) {
        val context = currentCoroutineContext()
        for (index in start until minOf(group.size, start + connection.commitWindow)) {
            context.ensureActive()
            if (probes[index]?.outcome?.getOrNull() != false) break
            val candidate = group[index].getOrThrow()
            val large = candidate.photo.byteCount > SMALL_PHOTO_BYTES
            if (large && index != start) break
            val commit = synchronized(lock) {
                begin(Request.COMMIT, "commit", "photo" to candidate.photo.json())
            }
            commits[index] = commit
            candidate.use { uploadBody(it, commit, progress, onProgress) }
            if (large) break
        }
    }

    private suspend fun uploadBody(
        prepared: PreparedPhoto, commit: Pending, progress: BatchProgress, update: (BatchProgress) -> Unit,
    ) {
        val photo = prepared.photo
        val context = currentCoroutineContext()
        val bytes = ByteArray(PHOTO_CHUNK_SIZE)
        var sent = 0L
        val meter = TransferMeter(progress, photo.byteCount, update)
        meter.report(0)
        val source = try { prepared.open() } catch (_: IOException) { null }
        val complete = source?.use { input ->
            var valid = true
            while (sent < photo.byteCount) {
                context.ensureActive()
                val remaining = if (connection.bodyReceipts) BODY_WINDOW_BYTES - sent % BODY_WINDOW_BYTES else bytes.size.toLong()
                val limit = minOf(bytes.size.toLong(), photo.byteCount - sent, remaining).toInt()
                val read = try { input.read(bytes, 0, limit) }
                catch (_: IOException) { -1 }
                if (read !in 1..limit) { valid = false; break }
                sent += read
                if (connection.bodyReceipts && sent < photo.byteCount && sent % BODY_WINDOW_BYTES == 0L) {
                    // Only large, serial commits reach a window. Arm the reader before a fast peer can reply.
                    val receipt = Pending(commit.id, Request.BODY, sent)
                    synchronized(lock) {
                        if (pending.firstOrNull() !== commit) throw IOException()
                        pending.addFirst(receipt)
                        wire.send(bytes, read)
                    }
                    awaitReply(receipt)
                } else {
                    wire.send(bytes, read)
                }
                meter.report(sent)
            }
            valid
        } ?: false
        synchronized(lock) {
            wire.send(Control.of(if (complete) "endBody" else "abortBody", "id" to JsonPrimitive(commit.id)))
            commit.bodySent = complete
        }
        if (complete) meter.finalizing()
    }

    private fun commitResult(pending: Pending, reply: Control): Result<Boolean> {
        val complete = pending.bodySent ?: throw ProtocolException()
        if (!complete) {
            if (reply.name != "itemError") throw ProtocolException()
            return Result.failure(PhotoException(PhotoFailure.SOURCE))
        }
        if (reply.name == "itemError") return Result.failure(PhotoException(PhotoFailure.fromReply(reply)))
        return Result.success(when (reply.string("result")) {
            "stored" -> true
            "alreadyPresent" -> false
            else -> throw ProtocolException()
        })
    }

    private fun begin(request: Request, name: String, vararg fields: Pair<String, JsonElement>): Pending {
        if (phase == Phase.CLOSED) throw IOException()
        val limit = when (request) {
            Request.PROBE -> PHOTO_GROUP_SIZE
            Request.COMMIT -> connection.commitWindow
            else -> 1
        }
        check(pending.isEmpty() || (pending.first().request == request && pending.size < limit))
        val operation = Pending(UUID.randomUUID().toString(), request)
        pending.addLast(operation)
        try {
            wire.send(Control.of(name, "id" to JsonPrimitive(operation.id), *fields))
        } catch (error: IOException) {
            pending.removeLast()
            throw error
        }
        return operation
    }

    private suspend fun awaitReply(pending: Pending, timeout: Long = 30_000): Control =
        withTimeout(timeout) { pending.reply.await() }

    private fun handle(message: Control) {
        when (message.name) {
            "offerBatch" -> handleOffer(message)
            "probe", "commit" -> receivePhoto(message)
            "finishBatch" -> finishReceiving(message)
            else -> reply(message)
        }
    }

    private fun handleOffer(message: Control) = synchronized(lock) {
        val id = message.requestId()
        val count = message.integer("total")
        if (count <= 0) throw ProtocolException()
        if (phase == Phase.OFFERING) {
            wire.send(Control.of("batchBusy", "id" to JsonPrimitive(id)))
        } else {
            if (phase != Phase.IDLE) throw ProtocolException()
            phase = Phase.REVIEWING
            review = scope.launch(Dispatchers.IO) {
                try {
                    val result = withTimeoutOrNull(reviewTimeoutMs) { onOffer(count) }
                    if (result == null) {
                        try { onReviewTimeout() } finally { disconnect() }
                        return@launch
                    }
                    val accepted = result == ReceiveDecision.ACCEPT
                    synchronized(lock) decision@{
                        if (phase != Phase.REVIEWING) return@decision
                        if (accepted) {
                            val initial = BatchProgress(count)
                            receiving = initial
                            onReceive(initial, false)
                        }
                        val reply = if (result == ReceiveDecision.BUSY) Control.of("batchBusy", "id" to JsonPrimitive(id))
                        else Control.of("batchDecision", "id" to JsonPrimitive(id), "accepted" to JsonPrimitive(accepted))
                        wire.send(reply)
                        phase = if (accepted) Phase.RECEIVING else Phase.IDLE
                    }
                } catch (_: IOException) {
                    disconnect()
                } catch (_: CancellationException) {
                    disconnect()
                }
            }
        }
    }

    private fun reply(message: Control) = synchronized(lock) {
        val operation = pending.firstOrNull() ?: throw ProtocolException()
        val allowed = when (operation.request) {
            Request.OFFER -> setOf("batchDecision", "batchBusy")
            Request.FINISH -> setOf("batchFinished")
            Request.PROBE -> setOf("presence", "itemError")
            Request.BODY -> setOf("bodyReceived")
            Request.COMMIT -> setOf("committed", "itemError")
        }
        if (message.name !in allowed || !operation.id.equals(message.requestId(), ignoreCase = true)) throw ProtocolException()
        when (operation.request) {
            Request.OFFER -> phase = if (message.name == "batchDecision" && message.boolean("accepted")) Phase.SENDING else Phase.IDLE
            Request.FINISH -> phase = Phase.IDLE
            Request.PROBE -> operation.outcome = probeResult(message)
            Request.BODY -> if (message.long("offset") != operation.offset) throw ProtocolException()
            Request.COMMIT -> operation.outcome = commitResult(operation, message)
        }
        pending.removeFirst()
        operation.reply.complete(message)
    }

    private fun receivePhoto(message: Control) {
        val progress = synchronized(lock) { receiving?.takeIf { phase == Phase.RECEIVING } } ?: throw ProtocolException()
        if (progress.completed >= progress.total) throw ProtocolException()
        val id = message.requestId()
        val photo = BackupPhoto.decode(message)
        val body = if (message.name == "commit") IncomingBody(wire, id, photo.byteCount, connection.bodyReceipts) else null
        val idField = "id" to JsonPrimitive(id)
        val result = try {
            if (body == null) {
                onReceive(progress.copy(stage = PhotoStage.CHECKING), false)
                Control.of("presence", idField, "result" to JsonPrimitive(if (library.contains(photo)) "alreadyPresent" else "missing"))
            } else {
                val meter = TransferMeter(progress, photo.byteCount) { onReceive(it, false) }
                meter.report(0)
                val stored = library.store(photo) { out ->
                    body.copy(out, meter::report)
                    meter.finalizing()
                }
                if (!body.ended) throw ProtocolException()
                Control.of("committed", idField, "result" to JsonPrimitive(if (stored) "stored" else "alreadyPresent"))
            }
        } catch (error: PhotoException) {
            try { body?.copy(null) {} } catch (_: PhotoException) { /* A peer abort leaves the wire aligned. */ }
            Control.of(
                "itemError", idField,
                "failure" to kotlinx.serialization.json.JsonObject(mapOf("code" to JsonPrimitive(error.failure.wireCode))),
            )
        }
        val next = when {
            result.name == "itemError" -> progress.copy(
                failed = progress.failed + 1, failures = progress.failures + PhotoFailure.fromReply(result),
            )
            result.string("result") == "alreadyPresent" -> progress.copy(skipped = progress.skipped + 1)
            result.string("result") == "stored" -> progress.copy(stored = progress.stored + 1)
            else -> progress
        }
        synchronized(lock) {
            if (phase != Phase.RECEIVING) throw IOException()
            receiving = next
            onReceive(next, false)
            wire.send(result)
        }
    }

    private fun finishReceiving(message: Control) = synchronized(lock) {
        val progress = receiving?.takeIf { phase == Phase.RECEIVING } ?: throw ProtocolException()
        val id = message.requestId()
        val failed = message.integer("failed")
        if (failed < progress.failed || failed != progress.total - progress.stored - progress.skipped) throw ProtocolException()
        wire.send(Control.of("batchFinished", "id" to JsonPrimitive(id)))
        receiving = null
        phase = Phase.IDLE
        val reasons = if (failed > progress.failed) progress.failures + PhotoFailure.SOURCE else progress.failures
        onReceive(progress.copy(failed = failed, failures = reasons), true)
    }

    override fun close() { closeSession() }

    /** Stops the connection and waits for the incoming reader to release any local file. */
    suspend fun closeAndWait() {
        closeSession()
        synchronized(lock) { reader }?.join()
    }

    private fun disconnect() {
        if (closeSession()) onDisconnected()
    }

    private fun closeSession(): Boolean {
        connection.close()
        synchronized(lock) {
            if (phase == Phase.CLOSED) return false
            phase = Phase.CLOSED
            pending.forEach { it.reply.completeExceptionally(IOException()) }
            pending.clear()
            receiving = null
            review?.cancel()
            reader?.cancel()
            return true
        }
    }

    private fun Control.requestId(): String {
        val id = string("id")
        return try {
            if (!UUID.fromString(id).toString().equals(id, ignoreCase = true)) throw ProtocolException()
            id
        } catch (_: IllegalArgumentException) {
            throw ProtocolException()
        }
    }
}

/**
 * Each send has a single writer. Published progress can only see its original prefix.
 * Growing the backing array geometrically avoids copying all preceding indices after each failure.
 */
private class FailedIndices private constructor(
    private val entries: IntArray,
    override val size: Int,
) : AbstractList<Int>(), RandomAccess {
    override fun get(index: Int): Int {
        if (index !in indices) throw IndexOutOfBoundsException()
        return entries[index]
    }

    companion object {
        fun append(previous: List<Int>, index: Int): FailedIndices {
            val size = previous.size
            val entries = when {
                previous !is FailedIndices -> IntArray(8)
                previous.entries.size == size -> previous.entries.copyOf(size * 2)
                else -> previous.entries
            }
            entries[size] = index
            return FailedIndices(entries, size + 1)
        }
    }
}

private class IncomingBody(
    private val wire: Wire, private val id: String, private val total: Long, private val bodyReceipts: Boolean,
) {
    private var received = 0L
    var ended = false
        private set

    fun copy(out: OutputStream?, progress: (Long) -> Unit) {
        while (!ended) {
            when (val frame = wire.read(IO_TIMEOUT_MS)) {
                is Frame.Bytes -> {
                    if (frame.length > total - received) throw ProtocolException()
                    if (bodyReceipts && frame.length > BODY_WINDOW_BYTES - received % BODY_WINDOW_BYTES) throw ProtocolException()
                    received += frame.length
                    try {
                        out?.write(frame.data, 0, frame.length)
                    } catch (_: IOException) {
                        throw PhotoException(PhotoFailure.STORAGE)
                    } finally {
                        // A failed write still consumed this frame. Unblock the sender so we can drain to endBody.
                        if (bodyReceipts && received < total && received % BODY_WINDOW_BYTES == 0L) {
                            wire.send(Control.of("bodyReceived", "id" to JsonPrimitive(id), "offset" to JsonPrimitive(received)))
                        }
                    }
                    progress(received)
                }
                is Frame.Message -> {
                    val message = frame.control
                    if (message.name == "abortBody") {
                        message.check("abortBody", id)
                        ended = true
                        throw PhotoException(PhotoFailure.SOURCE)
                    }
                    message.check("endBody", id)
                    if (received != total) throw ProtocolException()
                    ended = true
                }
            }
        }
    }
}

private class TransferMeter(
    private val progress: BatchProgress,
    private val size: Long,
    private val update: (BatchProgress) -> Unit,
) {
    private var last = 0L

    fun report(bytes: Long) {
        val now = System.nanoTime()
        if (bytes == 0L || bytes == size || now - last >= 150_000_000L) {
            last = now
            update(progress.copy(stage = PhotoStage.TRANSFERRING, bytes = bytes, byteCount = size))
        }
    }

    fun finalizing() = update(progress.copy(stage = PhotoStage.FINALIZING, bytes = size, byteCount = size))
}
