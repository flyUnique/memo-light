package com.memolight.android.pairing

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothServerSocket
import android.bluetooth.BluetoothSocket
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.BluetoothLeAdvertiser
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.ParcelUuid
import androidx.core.content.ContextCompat
import com.memolight.protocol.PairingChannel
import java.io.Closeable
import java.io.IOException
import java.net.Socket
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

internal fun nearbyHostPermissions(): Array<String> =
    if (Build.VERSION.SDK_INT >= 31) arrayOf(Manifest.permission.BLUETOOTH_CONNECT, Manifest.permission.BLUETOOTH_ADVERTISE)
    else emptyArray()

internal fun nearbyAdvertisement(id: String, channel: PairingChannel): ByteArray =
    "ML$id${if (channel == PairingChannel.BLUETOOTH) 'B' else 'L'}".encodeToByteArray()

internal fun readNearbyPayload(payload: ByteArray, offset: Int, mtu: Int): ByteArray? =
    if (offset !in 0..payload.size || mtu !in 2..517) null else payload.copyOfRange(offset, minOf(payload.size, offset + mtu - 1))

/** Publishes the public offer and routes Bluetooth ciphertext through a private loopback listener. */
@SuppressLint("MissingPermission")
internal class BluetoothPublication(private val context: Context, private val onFailure: () -> Unit) : Closeable {
    private val manager = context.getSystemService(BluetoothManager::class.java)
    private val serviceReady = CompletableDeferred<Boolean>()
    private val advertising = CompletableDeferred<Boolean>()
    private val negotiatedMtus = ConcurrentHashMap<BluetoothDevice, Int>()
    @Volatile private var pending = true
    private var closed = false
    private var receivingStateChanges = false
    @Volatile private var gatt: BluetoothGattServer? = null
    private var advertiser: BluetoothLeAdvertiser? = null
    private var server: BluetoothServerSocket? = null
    private var connectedPeer: BluetoothSocket? = null
    private var connectedLocal: Socket? = null

    private val advertisingCallback = object : AdvertiseCallback() {
        override fun onStartSuccess(settings: AdvertiseSettings) { advertising.complete(true) }
        override fun onStartFailure(errorCode: Int) { advertising.complete(false) }
    }

    private val adapterState = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action == BluetoothAdapter.ACTION_STATE_CHANGED && pending) {
                val powered = try { manager?.adapter?.isEnabled == true } catch (_: SecurityException) { false }
                if (!powered) onFailure()
            }
        }
    }

    suspend fun start(displayId: String, channel: PairingChannel, offer: (Int) -> ByteArray) {
        val lead = ParcelUuid(NEARBY_SERVICE)
        synchronized(this) {
            val bluetooth = manager ?: throw bluetoothFailure()
            val adapter = bluetooth.adapter ?: throw bluetoothFailure()
            if (!pending || !adapter.isEnabled) throw bluetoothFailure()
            advertiser = adapter.bluetoothLeAdvertiser ?: throw bluetoothFailure()
            val psm = if (channel == PairingChannel.BLUETOOTH) {
                adapter.listenUsingInsecureL2capChannel().also { server = it }.psm
                    .takeIf { it in 1..255 } ?: throw bluetoothFailure()
            } else 0
            val characteristic = BluetoothGattCharacteristic(
                NEARBY_OFFER, BluetoothGattCharacteristic.PROPERTY_READ, BluetoothGattCharacteristic.PERMISSION_READ,
            )
            val service = BluetoothGattService(NEARBY_SERVICE, BluetoothGattService.SERVICE_TYPE_PRIMARY)
            service.addCharacteristic(characteristic)
            val payload = offer(psm)
            val currentGatt = bluetooth.openGattServer(context, callbacks(payload)) ?: throw bluetoothFailure()
            gatt = currentGatt
            if (!currentGatt.addService(service)) throw bluetoothFailure()
            ContextCompat.registerReceiver(
                context, adapterState, IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED), ContextCompat.RECEIVER_EXPORTED,
            )
            receivingStateChanges = true
        }
        if (withTimeoutOrNull(5_000) { serviceReady.await() } != true) throw bluetoothFailure()
        synchronized(this) {
            if (!pending) throw bluetoothFailure()
            val settings = AdvertiseSettings.Builder().setConnectable(true)
                .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY).build()
            val primary = AdvertiseData.Builder().addServiceUuid(lead).build()
            // Keep the UUID visible to scanners and the per-invitation hint in a separate legacy packet.
            val response = AdvertiseData.Builder().addServiceData(lead, nearbyAdvertisement(displayId, channel)).build()
            advertiser?.startAdvertising(settings, primary, response, advertisingCallback) ?: throw bluetoothFailure()
        }
        if (withTimeoutOrNull(5_000) { advertising.await() } != true) throw bluetoothFailure()
    }

    private fun callbacks(payload: ByteArray) = object : BluetoothGattServerCallback() {
        override fun onServiceAdded(status: Int, service: BluetoothGattService) {
            if (service.uuid == NEARBY_SERVICE) serviceReady.complete(status == BluetoothGatt.GATT_SUCCESS)
        }

        override fun onConnectionStateChange(device: BluetoothDevice, status: Int, state: Int) {
            if (state == BluetoothProfile.STATE_DISCONNECTED) negotiatedMtus.remove(device)
        }

        override fun onMtuChanged(device: BluetoothDevice, mtu: Int) {
            if (mtu in 23..517) negotiatedMtus[device] = mtu
        }

        override fun onCharacteristicReadRequest(
            device: BluetoothDevice,
            requestId: Int,
            offset: Int,
            characteristic: BluetoothGattCharacteristic,
        ) {
            val bytes = if (pending && characteristic.uuid == NEARBY_OFFER) {
                readNearbyPayload(payload, offset, negotiatedMtus[device] ?: 23)
            } else null
            val status = when {
                !pending || characteristic.uuid != NEARBY_OFFER -> BluetoothGatt.GATT_FAILURE
                bytes == null -> BluetoothGatt.GATT_INVALID_OFFSET
                else -> BluetoothGatt.GATT_SUCCESS
            }
            try { gatt?.sendResponse(device, requestId, status, offset, bytes) }
            catch (_: SecurityException) { /* The permission may have been revoked. */ }
        }
    }

    suspend fun bridge(openLocalBridge: () -> Socket) {
        val listener = synchronized(this) { server } ?: return
        while (pending) {
            val peer = try { listener.accept() } catch (_: IOException) {
                if (pending) throw bluetoothFailure()
                return
            }
            try {
                synchronized(this) {
                    if (!pending) return
                    connectedPeer = peer
                }
                val local = openLocalBridge()
                try {
                    synchronized(this) {
                        if (!pending) return
                        connectedLocal = local
                    }
                    forward(peer, local)
                } finally {
                    local.closeSafely()
                }
            } catch (_: IOException) {
                // A peer may disconnect before a valid handshake. Keep the pending invitation available.
            } finally {
                peer.closeSafely()
                synchronized(this) {
                    connectedPeer = null
                    connectedLocal = null
                }
            }
        }
    }

    private suspend fun forward(peer: BluetoothSocket, local: Socket) = coroutineScope {
        launch {
            try { peer.inputStream.copyTo(local.getOutputStream(), 64 * 1024) }
            catch (_: IOException) { /* End the bridge if either peer closes. */ }
            finally {
                local.closeSafely()
                peer.closeSafely()
            }
        }
        try { local.getInputStream().copyTo(peer.outputStream, peer.maxTransmitPacketSize.coerceIn(1, 64 * 1024)) }
        finally {
            local.closeSafely()
            peer.closeSafely()
        }
    }

    /** Withdraws discovery without closing the accepted connection's transport. */
    @Synchronized
    fun stopPublishing() {
        if (!pending) return
        pending = false
        serviceReady.complete(false)
        advertising.complete(false)
        if (receivingStateChanges) context.unregisterReceiver(adapterState)
        server?.closeSafely()
        server = null
        try { advertiser?.stopAdvertising(advertisingCallback) }
        catch (_: IllegalStateException) { /* Bluetooth has been turned off. */ }
        catch (_: SecurityException) { /* The permission may have been revoked. */ }
        advertiser = null
        // Keep the accepted CoC link, and remove the expired offer before another invitation registers its service.
        try { gatt?.clearServices() }
        catch (_: IllegalStateException) { /* Bluetooth has been turned off. */ }
        catch (_: SecurityException) { /* The permission may have been revoked. */ }
    }

    @Synchronized
    override fun close() {
        if (closed) return
        closed = true
        stopPublishing()
        connectedLocal?.closeSafely()
        connectedPeer?.closeSafely()
        try { gatt?.close() } catch (_: SecurityException) { /* The permission may have been revoked. */ }
        gatt = null
        negotiatedMtus.clear()
    }
}

private fun Closeable.closeSafely() {
    try { close() } catch (_: IOException) { /* The transport is already unusable. */ }
    catch (_: SecurityException) { /* The permission may have been revoked. */ }
}
