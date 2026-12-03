package com.memolight.protocol

import java.io.Closeable
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.sync.Semaphore

/** Recipients share an immutable snapshot while their preparation windows overlap.
 * Closing the last borrow deletes the snapshot. A recipient that reaches this photo later prepares it again.
 */
class SharedPhotoSnapshots(
    count: Int,
    private val prepare: (Int, () -> Unit) -> PreparedPhoto,
) {
    private class Slot {
        var snapshot: PreparedPhoto? = null
        var descriptor: BackupPhoto? = null
        var borrowers = 0
    }

    private val slots = Array(count) { Slot() }

    /** Call off the UI thread. The caller owns the borrow and closes it even on cancellation. */
    fun acquire(index: Int, checkActive: () -> Unit): PreparedPhoto {
        val slot = slots[index]
        return synchronized(slot) {
            checkActive()
            val snapshot = slot.snapshot ?: prepare(index, checkActive).also {
                val previous = slot.descriptor
                if (previous != null && (previous.digest != it.photo.digest || previous.byteCount != it.photo.byteCount)) {
                    it.close()
                    throw PhotoException(PhotoFailure.SOURCE)
                }
                slot.descriptor = it.photo
                slot.snapshot = it
            }
            slot.borrowers++
            snapshot.borrow { release(slot) }
        }
    }

    private fun release(slot: Slot) = synchronized(slot) {
        slot.borrowers--
        if (slot.borrowers == 0) {
            val snapshot = slot.snapshot
            slot.snapshot = null
            snapshot?.close()
        }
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
