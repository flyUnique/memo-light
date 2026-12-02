package com.memolight.android.backup

import com.memolight.protocol.PairingChannel
import com.memolight.protocol.PhotoException
import com.memolight.protocol.PreparedPhoto
import java.io.Closeable
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.sync.Semaphore

/** Each intended recipient owns one reader. Originals are released when the last reader consumes or skips them. */
internal class SharedPhotoSnapshots(
    count: Int,
    recipients: Int,
    private val prepare: (Int) -> PreparedPhoto,
) : Closeable {
    private class Slot(recipients: Int) {
        val remaining = AtomicInteger(recipients)
        var result: Result<PreparedPhoto>? = null
    }

    private val slots = Array(count) { Slot(recipients) }

    fun reader(): Reader = Reader()

    inner class Reader : Closeable {
        private var nextIndex = 0

        fun acquire(index: Int, checkActive: () -> Unit): PreparedPhoto {
            check(index == nextIndex)
            nextIndex++
            val slot = slots[index]
            try {
                checkActive()
                val snapshot = synchronized(slot) {
                    checkActive()
                    val result = slot.result ?: try {
                        Result.success(prepare(index))
                    } catch (error: PhotoException) {
                        Result.failure(error)
                    }.also { slot.result = it }
                    result.getOrThrow()
                }
                checkActive()
                return snapshot.borrow { consume(slot) }
            } catch (error: Exception) {
                consume(slot)
                throw error
            }
        }

        override fun close() {
            while (nextIndex < slots.size) consume(slots[nextIndex++])
        }
    }

    private fun consume(slot: Slot) {
        if (slot.remaining.decrementAndGet() == 0) release(slot)
    }

    private fun release(slot: Slot) = synchronized(slot) {
        slot.result?.getOrNull()?.close()
        slot.result = null
    }

    /** The batch owner closes only after all reader jobs have finished. */
    override fun close() = slots.forEach(::release)
}

internal class TransferSlots {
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
