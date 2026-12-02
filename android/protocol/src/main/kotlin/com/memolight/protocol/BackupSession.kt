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
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.JsonPrimitive

sealed interface SendResult {
    data class Completed(val progress: BatchProgress) : SendResult
    data object Declined : SendResult
    data object Busy : SendResult
}

/** Local consent or transfer capacity for a newly offered batch. */
enum class ReceiveDecision { ACCEPT, DECLINE, BUSY }

/** Bidirectional backup on an approved connection. The caller supplies explicit per-batch consent. */
class BackupSession(
    private val connection: LanConnection,
    private val scope: CoroutineScope,
    private val library: BackupLibrary,
    private val onOffer: suspend (Int) -> ReceiveDecision,
    private val onReceive: (BatchProgress, Boolean) -> Unit,
    private val onDisconnected: () -> Unit,
) : Closeable {
    private enum class Phase { IDLE, OFFERING, SENDING, REVIEWING, RECEIVING, CLOSED }
    private enum class Request { OFFER, PROBE, COMMIT, FINISH }

    private class Pending(val id: String, val request: Request) {
        val reply = CompletableDeferred<Control>()
    }

    private val lock = Any()
    private val wire = connection.wire
    private var phase = Phase.IDLE
    private var pending: Pending? = null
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
            var progress = BatchProgress(count)
            onProgress(progress)
            val context = currentCoroutineContext()
            for (index in 0 until count) {
                context.ensureActive()
                try {
                    onProgress(progress.copy(stage = PhotoStage.PREPARING))
                    prepare(index, context::ensureActive).use { prepared ->
                        onProgress(progress.copy(stage = PhotoStage.CHECKING))
                        val duplicate = probe(prepared.photo)
                        val stored = !duplicate && upload(prepared, progress, onProgress)
                        progress = if (stored) progress.copy(stored = progress.stored + 1)
                        else progress.copy(skipped = progress.skipped + 1)
                    }
                } catch (error: PhotoException) {
                    progress = progress.copy(failed = progress.failed + 1, failures = progress.failures + error.failure)
                }
                onProgress(progress)
            }
            val finish = synchronized(lock) { begin(Request.FINISH, "finishBatch", "failed" to JsonPrimitive(progress.failed)) }
            awaitReply(finish)
            SendResult.Completed(progress)
        } catch (error: CancellationException) {
            disconnect()
            throw error
        } catch (error: IOException) {
            disconnect()
            throw error
        }
    }

    private suspend fun probe(photo: BackupPhoto): Boolean {
        val probe = synchronized(lock) { begin(Request.PROBE, "probe", "photo" to photo.json()) }
        val result = awaitReply(probe)
        if (result.name == "itemError") throw PhotoException(PhotoFailure.fromReply(result))
        return when (result.string("result")) {
            "alreadyPresent" -> true
            "missing" -> false
            else -> throw ProtocolException()
        }
    }

    private suspend fun upload(prepared: PreparedPhoto, progress: BatchProgress, update: (BatchProgress) -> Unit): Boolean {
        val photo = prepared.photo
        val commit = synchronized(lock) { begin(Request.COMMIT, "commit", "photo" to photo.json()) }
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
                val read = try { input.read(bytes, 0, minOf(bytes.size.toLong(), photo.byteCount - sent).toInt()) }
                catch (_: IOException) { -1 }
                if (read <= 0) { valid = false; break }
                wire.send(bytes, read)
                sent += read
                meter.report(sent)
            }
            valid
        } ?: false
        wire.send(Control.of(if (complete) "endBody" else "abortBody", "id" to JsonPrimitive(commit.id)))
        if (complete) meter.finalizing()
        val reply = awaitReply(commit)
        if (!complete) throw PhotoException(PhotoFailure.SOURCE)
        if (reply.name == "itemError") throw PhotoException(PhotoFailure.fromReply(reply))
        return when (reply.string("result")) {
            "stored" -> true
            "alreadyPresent" -> false
            else -> throw ProtocolException()
        }
    }

    private fun begin(request: Request, name: String, vararg fields: Pair<String, kotlinx.serialization.json.JsonElement>): Pending {
        if (phase == Phase.CLOSED) throw IOException()
        check(pending == null)
        val operation = Pending(UUID.randomUUID().toString(), request)
        pending = operation
        try {
            wire.send(Control.of(name, "id" to JsonPrimitive(operation.id), *fields))
        } catch (error: IOException) {
            pending = null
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
                    val result = withTimeout(90_000) { onOffer(count) }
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
        val operation = pending ?: throw ProtocolException()
        val allowed = when (operation.request) {
            Request.OFFER -> setOf("batchDecision", "batchBusy")
            Request.FINISH -> setOf("batchFinished")
            Request.PROBE -> setOf("presence", "itemError")
            Request.COMMIT -> setOf("committed", "itemError")
        }
        if (message.name !in allowed || !operation.id.equals(message.requestId(), ignoreCase = true)) throw ProtocolException()
        when (operation.request) {
            Request.OFFER -> phase = if (message.name == "batchDecision" && message.boolean("accepted")) Phase.SENDING else Phase.IDLE
            Request.FINISH -> phase = Phase.IDLE
            else -> Unit
        }
        pending = null
        operation.reply.complete(message)
    }

    private fun receivePhoto(message: Control) {
        val progress = synchronized(lock) { receiving?.takeIf { phase == Phase.RECEIVING } } ?: throw ProtocolException()
        if (progress.completed >= progress.total) throw ProtocolException()
        val id = message.requestId()
        val photo = BackupPhoto.decode(message)
        val body = if (message.name == "commit") IncomingBody(wire, id, photo.byteCount) else null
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
            pending?.reply?.completeExceptionally(IOException())
            pending = null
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

private class IncomingBody(private val wire: Wire, private val id: String, private val total: Long) {
    private var received = 0L
    var ended = false
        private set

    fun copy(out: OutputStream?, progress: (Long) -> Unit) {
        while (!ended) {
            when (val frame = wire.read(IO_TIMEOUT_MS)) {
                is Frame.Bytes -> {
                    if (frame.length > total - received) throw ProtocolException()
                    received += frame.length
                    try { out?.write(frame.data, 0, frame.length) } catch (_: IOException) { throw PhotoException(PhotoFailure.STORAGE) }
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
