package com.memolight.protocol

import java.io.Closeable
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.job
import kotlinx.coroutines.sync.Semaphore

/** One selection owns its first verified descriptors across submissions. Only readers own temporary bytes. */
class SharedPhotoSnapshots(
    count: Int,
    private val prepare: ((Int, () -> Unit) -> PreparedPhoto)? = null,
) {
    private class Preparation(val checkActive: () -> Unit) {
        val done = CountDownLatch(1)
        fun cancelled() = try {
            checkActive()
            false
        } catch (_: CancellationException) {
            true
        }
    }

    private class Slot {
        var snapshot: PreparedPhoto? = null
        @Volatile var descriptor: BackupPhoto? = null
        var preparing: Preparation? = null
        var borrowers = 0
    }

    private val slots = Array(count) { Slot() }

    /** No original has been successfully read for at least one item. */
    val hasUnprepared: Boolean get() = slots.any { it.descriptor == null }

    /** Returns whether subsequent preparations will be checked against the first digest and length. */
    fun hasPrepared(index: Int): Boolean = slots[index].descriptor != null

    /** Call off the UI thread. Close each borrow even on cancellation. */
    fun acquire(index: Int, checkActive: () -> Unit): PreparedPhoto =
        acquire(index, checkActive, checkNotNull(prepare))

    /**
     * Supplies an attempt-specific reader, for example one using a platform cancellation signal.
     * Both activity checks must be safe to call from other workers and signal cancellation by throwing
     * [CancellationException]. A cancelled provider cannot hold the slot while it unwinds.
     */
    fun acquire(index: Int, checkActive: () -> Unit, read: (Int, () -> Unit) -> PreparedPhoto): PreparedPhoto {
        val slot = slots[index]
        val mine = Preparation(checkActive)
        while (true) {
            checkActive()
            val current = synchronized(slot) {
                slot.snapshot?.let { return borrow(slot, it) }
                val previous = slot.preparing
                if (previous == null || previous.cancelled()) {
                    slot.preparing = mine
                    null
                } else previous
            } ?: break
            current.done.await(50, TimeUnit.MILLISECONDS)
        }

        var pending: PreparedPhoto? = null
        try {
            val prepared = read(index, checkActive)
            pending = prepared
            return synchronized(slot) {
                checkActive()
                if (slot.preparing !== mine) throw CancellationException()
                val previous = slot.descriptor
                if (previous != null && (previous.digest != prepared.photo.digest || previous.byteCount != prepared.photo.byteCount)) {
                    throw PhotoException(PhotoFailure.CHANGED)
                }
                if (previous == null) slot.descriptor = prepared.photo
                slot.snapshot = prepared
                pending = null
                borrow(slot, prepared)
            }
        } finally {
            synchronized(slot) { if (slot.preparing === mine) slot.preparing = null }
            mine.done.countDown()
            pending?.close()
        }
    }

    private fun borrow(slot: Slot, snapshot: PreparedPhoto): PreparedPhoto {
        slot.borrowers++
        return snapshot.borrow {
            val last = synchronized(slot) {
                slot.borrowers--
                (slot.borrowers == 0).also { if (it) slot.snapshot = null }
            }
            if (last) snapshot.close()
        }
    }
}

/**
 * One outbound batch for one peer. Call [run] and [cancel] on the workspace's serial dispatcher.
 * Cancelling releases the slot immediately even if a provider cannot return from blocking I/O yet.
 */
class OutgoingTransfer {
    private var job: Job? = null
    private var lease: Closeable? = null
    private var ended = false

    suspend fun run(slots: TransferSlots, channel: PairingChannel, send: suspend () -> Unit) = coroutineScope {
        if (ended) return@coroutineScope
        check(job == null)
        job = coroutineContext.job
        try {
            lease = slots.reserve(channel)
            send()
        } finally {
            ended = true
            job = null
            release()
        }
    }

    fun cancel() {
        ended = true
        job?.cancel()
        release()
    }

    private fun release() {
        lease?.close()
        lease = null
    }
}

/** Limits parallel batches for one workspace. Release the returned lease after the batch finishes. */
class TransferSlots {
    private val total = Semaphore(2)
    private val bluetooth = Semaphore(1)

    suspend fun reserve(channel: PairingChannel): Closeable {
        val usesBluetooth = channel == PairingChannel.BLUETOOTH
        if (usesBluetooth) bluetooth.acquire()
        try {
            total.acquire()
        } catch (error: CancellationException) {
            if (usesBluetooth) bluetooth.release()
            throw error
        }
        return reservation(usesBluetooth)
    }

    fun tryReserve(channel: PairingChannel): Closeable? {
        val usesBluetooth = channel == PairingChannel.BLUETOOTH
        if (usesBluetooth && !bluetooth.tryAcquire()) return null
        if (!total.tryAcquire()) {
            if (usesBluetooth) bluetooth.release()
            return null
        }
        return reservation(usesBluetooth)
    }

    private fun reservation(usesBluetooth: Boolean): Closeable {
        val released = AtomicBoolean()
        return Closeable {
            if (released.compareAndSet(false, true)) {
                total.release()
                if (usesBluetooth) bluetooth.release()
            }
        }
    }
}
