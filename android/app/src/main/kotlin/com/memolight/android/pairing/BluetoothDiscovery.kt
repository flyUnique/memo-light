package com.memolight.android.pairing

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import com.memolight.protocol.LanConnection
import com.memolight.protocol.NearbyOffer
import com.memolight.protocol.NearbyStream
import com.memolight.protocol.PairingChannel
import com.memolight.protocol.PairingException
import com.memolight.protocol.PairingFailure
import java.io.Closeable
import java.net.InetSocketAddress
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.mapNotNull
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

internal class NearbyDevice(
    val device: BluetoothDevice,
    val displayId: String,
    val channel: PairingChannel,
    val payload: ByteArray? = null,
)

internal val NEARBY_SERVICE = UUID.fromString("7AB491DF-A2D9-46ED-8BA5-0B6929C57064")
internal val NEARBY_OFFER = UUID.fromString("7AB491DF-A2D9-46ED-8BA5-0B6929C57065")
private val ADVERTISEMENT = Regex("ML([0-9A-F]{6})([LB])")

// The caller checks the version-appropriate permissions immediately before starting the operation.
@SuppressLint("MissingPermission")
internal class BluetoothDiscovery(private val context: Context) {
    private val manager = context.getSystemService(BluetoothManager::class.java)

    fun search() = devices().mapNotNull { result ->
        val record = result.scanRecord
        val serviceHint = record?.getServiceData(ParcelUuid(NEARBY_SERVICE))?.decodeToString()
        val hint = serviceHint?.let(ADVERTISEMENT::matchEntire) ?: record?.deviceName?.let(ADVERTISEMENT::matchEntire)
        if (hint != null) {
            val channel = if (hint.groupValues[2] == "B") PairingChannel.BLUETOOTH else PairingChannel.LAN
            NearbyDevice(result.device, hint.groupValues[1], channel)
        } else try {
            withOffer(result.device) { NearbyDevice(result.device, it.offer.displayId, it.offer.channel, it.payload) }
        } catch (_: PairingException) {
            // A malformed or stale advertisement has no entry in the nearby list.
            null
        }
    }

    suspend fun join(
        device: NearbyDevice,
        connection: LanConnection,
        resolve: suspend (NearbyOffer) -> InetSocketAddress,
    ): String = withOffer(device.device) { current ->
        val offer = current.offer
        if (offer.displayId != device.displayId || offer.channel != device.channel ||
            device.payload?.contentEquals(current.payload) == false
        ) throw PairingException(PairingFailure.EXPIRED)
        val address = if (offer.channel == PairingChannel.LAN) resolve(offer) else null
        withContext(Dispatchers.IO) {
            if (address != null) connection.joinNearby(offer, address)
            else connection.joinNearby(offer) { current.openStream(device.device) }
        }
    }

    private fun devices() = callbackFlow<ScanResult> {
        val scanner = try { manager?.adapter?.bluetoothLeScanner } catch (_: SecurityException) { null }
            ?: throw bluetoothFailure()
        val seen = mutableSetOf<BluetoothDevice>()
        val callback = object : ScanCallback() {
            override fun onScanResult(callbackType: Int, result: ScanResult) {
                if (!result.isConnectable) return
                synchronized(seen) {
                    if (seen.size < 8 && seen.add(result.device)) trySend(result)
                }
            }

            override fun onScanFailed(errorCode: Int) {
                close(bluetoothFailure())
            }
        }
        val filter = ScanFilter.Builder().setServiceUuid(ParcelUuid(NEARBY_SERVICE)).build()
        val settings = ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build()
        try { scanner.startScan(listOf(filter), settings, callback) }
        catch (_: IllegalStateException) { throw bluetoothFailure() }
        catch (_: SecurityException) { throw bluetoothFailure() }
        awaitClose {
            try { scanner.stopScan(callback) }
            catch (_: IllegalStateException) { /* Bluetooth may have been turned off. */ }
            catch (_: SecurityException) { /* Permission may have been revoked. */ }
        }
    }

    private suspend fun <T> withOffer(device: BluetoothDevice, use: suspend (GattOffer) -> T): T {
        var read: GattOffer? = null
        try {
            val offer = withTimeoutOrNull(5_000) { connectGatt(device).also { read = it } } ?: throw bluetoothFailure()
            return use(offer)
        } finally {
            read?.closeIfUnattached()
        }
    }

    private suspend fun connectGatt(device: BluetoothDevice): GattOffer =
        suspendCancellableCoroutine { continuation ->
            val callback = object : BluetoothGattCallback() {
                private fun fail(gatt: BluetoothGatt? = null) {
                    if (continuation.isActive) {
                        gatt?.closeSafely()
                        continuation.resumeWithException(bluetoothFailure())
                    }
                }

                private fun accept(gatt: BluetoothGatt, value: ByteArray, status: Int) {
                    if (!continuation.isActive) return
                    if (status != BluetoothGatt.GATT_SUCCESS) {
                        fail(gatt)
                        return
                    }
                    val offer = try { NearbyOffer.parse(value) } catch (error: PairingException) {
                        gatt.closeSafely()
                        continuation.resumeWithException(error)
                        return
                    }
                    continuation.resume(GattOffer(gatt, offer, value.copyOf())) { _, offer, _ -> offer.close() }
                }

                override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) {
                    if (!continuation.isActive) return
                    if (status == BluetoothGatt.GATT_SUCCESS && newState == BluetoothProfile.STATE_CONNECTED) {
                        try {
                            if (!gatt.requestMtu(185) && !gatt.discoverServices()) fail(gatt)
                        } catch (_: SecurityException) { fail(gatt) }
                    } else {
                        fail(gatt)
                    }
                }

                override fun onMtuChanged(gatt: BluetoothGatt, mtu: Int, status: Int) {
                    if (!continuation.isActive) return
                    try {
                        if (!gatt.discoverServices()) fail(gatt)
                    } catch (_: SecurityException) { fail(gatt) }
                }

                override fun onServicesDiscovered(gatt: BluetoothGatt, status: Int) {
                    if (!continuation.isActive) return
                    val value = gatt.getService(NEARBY_SERVICE)?.getCharacteristic(NEARBY_OFFER)
                    try {
                        if (status != BluetoothGatt.GATT_SUCCESS || value == null || !gatt.readCharacteristic(value)) fail(gatt)
                    } catch (_: SecurityException) { fail(gatt) }
                }

                override fun onCharacteristicRead(
                    gatt: BluetoothGatt,
                    characteristic: BluetoothGattCharacteristic,
                    value: ByteArray,
                    status: Int,
                ) {
                    if (characteristic.uuid == NEARBY_OFFER) accept(gatt, value, status)
                }

                @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
                override fun onCharacteristicRead(gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic, status: Int) {
                    if (Build.VERSION.SDK_INT < 33 && characteristic.uuid == NEARBY_OFFER) {
                        accept(gatt, characteristic.value ?: ByteArray(0), status)
                    }
                }
            }
            val gatt = try {
                device.connectGatt(
                    context, false, callback, BluetoothDevice.TRANSPORT_LE,
                    BluetoothDevice.PHY_LE_1M_MASK, Handler(Looper.getMainLooper()),
                )
            } catch (_: SecurityException) {
                null
            }
            if (gatt == null) continuation.resumeWithException(bluetoothFailure())
            else continuation.invokeOnCancellation { gatt.closeSafely() }
        }

    private class GattOffer(private val gatt: BluetoothGatt, val offer: NearbyOffer, val payload: ByteArray) : Closeable {
        private val closed = AtomicBoolean()
        private val attached = AtomicBoolean()

        /** Keeps the original GATT link until the CoC stream closes, including during connect. */
        fun openStream(device: BluetoothDevice): NearbyStream {
            val socket = device.createInsecureL2capChannel(offer.psm)
            attached.set(true)
            return object : NearbyStream {
                override val inputStream get() = socket.inputStream
                override val outputStream get() = socket.outputStream
                override val writeSize get() = socket.maxTransmitPacketSize
                override fun connect() = socket.connect()
                override fun close() {
                    try { socket.close() } finally { this@GattOffer.close() }
                }
            }
        }

        fun closeIfUnattached() {
            if (!attached.get()) close()
        }

        override fun close() {
            if (closed.compareAndSet(false, true)) gatt.closeSafely()
        }
    }


}

internal fun nearbyBluetoothPermissions(): Array<String> =
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) arrayOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT)
    else arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)

@SuppressLint("MissingPermission")
private fun BluetoothGatt.closeSafely() {
    try { close() } catch (_: SecurityException) { /* Permission may have been revoked. */ }
}

internal fun bluetoothFailure() = PairingException(PairingFailure.BLUETOOTH)
