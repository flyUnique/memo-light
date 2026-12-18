package com.memolight.android.pairing

import android.content.Context
import com.memolight.protocol.HostRoute
import com.memolight.protocol.HostedPairing
import com.memolight.protocol.LanHost
import com.memolight.protocol.PairingChannel
import com.memolight.protocol.PairingException
import com.memolight.protocol.PairingFailure
import java.io.Closeable
import java.io.IOException
import java.time.Duration
import java.time.Instant
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

internal class HostRequest(
    val channel: PairingChannel,
    val nearby: Boolean = false,
    val tailnetAddress: String = "",
    val relayHost: String = "",
    val relayPort: Int = 443,
) {
    val publishesBluetooth: Boolean get() = nearby || channel == PairingChannel.BLUETOOTH
}

internal class PublishedInvitation(val displayId: String, val code: String?, val expiresAt: Instant) {
    fun secondsRemaining(now: Instant = Instant.now()): Long {
        val remaining = Duration.between(now, expiresAt)
        return if (remaining.isNegative) 0 else remaining.seconds + if (remaining.nano == 0) 0 else 1
    }
}

/** Owns platform publication and its accepted BLE transport until the connection ends. */
internal class AndroidInvitationHost(
    private val context: Context,
    private val settings: PairingHostSettingsStore,
    private val request: HostRequest,
    private val onBluetoothFailure: (AndroidInvitationHost) -> Unit,
) : Closeable {
    private var closed = false
    private var host: LanHost? = null
    private var lan: LanPublication? = null
    private var nearby: BluetoothPublication? = null
    private var bridge: Job? = null

    suspend fun start(scope: CoroutineScope): PublishedInvitation {
        val route = route()
        val identity = PairingIdentity.load()
        val current = synchronized(this) {
            ensureOpen()
            LanHost(identity.context, identity.fingerprint, route, request.nearby).also { host = it }
        }
        current.start()
        if (route is HostRoute.Lan) {
            val publication = synchronized(this) {
                ensureOpen()
                LanPublication(context, current.serviceName, current.localPort).also { lan = it }
            }
            publication.start()
        }
        if (request.publishesBluetooth) {
            val publication = synchronized(this) {
                ensureOpen()
                BluetoothPublication(context, ::bluetoothInterrupted).also { nearby = it }
            }
            try {
                publication.start(current.displayId, request.channel, current::nearbyPayload)
                if (route == HostRoute.Bluetooth) synchronized(this) {
                    ensureOpen()
                    bridge = scope.launch(Dispatchers.IO) {
                        try { publication.bridge(current::openBluetoothBridge) }
                        catch (_: IOException) { bluetoothInterrupted() }
                        catch (_: SecurityException) { bluetoothInterrupted() }
                    }
                }
            } catch (error: CancellationException) { throw error }
            catch (_: IOException) { throw bluetoothFailure() }
            catch (_: SecurityException) { throw bluetoothFailure() }
            catch (_: IllegalStateException) { throw bluetoothFailure() }
            catch (_: UnsupportedOperationException) { throw bluetoothFailure() }
        }
        return PublishedInvitation(current.displayId, current.invitationCode, current.expiresAt)
    }

    fun accept(): HostedPairing {
        val current = synchronized(this) {
            ensureOpen()
            checkNotNull(host)
        }
        val accepted = current.accept()
        try {
            synchronized(this) {
                ensureOpen()
                lan?.close()
                lan = null
                if (request.channel == PairingChannel.BLUETOOTH) nearby?.stopPublishing()
                else {
                    nearby?.close()
                    nearby = null
                }
            }
            return accepted
        } catch (error: Exception) {
            accepted.connection.close()
            throw error
        }
    }

    private fun bluetoothInterrupted() = onBluetoothFailure(this)

    private fun route(): HostRoute = when (request.channel) {
        PairingChannel.LAN -> HostRoute.Lan(link = if (request.nearby) null else context.currentLanLink())
        PairingChannel.TAILSCALE -> HostRoute.Tailnet(request.tailnetAddress.trim())
        PairingChannel.RELAY -> {
            val host = request.relayHost.trim()
            val port = request.relayPort
            val key = settings.relayCredential(host, port).orEmpty()
            if (!RELAY_KEY.matches(key)) throw PairingException(PairingFailure.RELAY)
            HostRoute.Relay(host, port, key)
        }
        PairingChannel.BLUETOOTH -> HostRoute.Bluetooth
    }

    private fun ensureOpen() {
        if (closed) throw IOException()
    }

    @Synchronized
    override fun close() {
        if (closed) return
        closed = true
        host?.close()
        host = null
        lan?.close()
        lan = null
        nearby?.close()
        nearby = null
        bridge?.cancel()
        bridge = null
    }

    companion object {
        val RELAY_KEY = Regex("[0-9a-fA-F]{64}")
    }
}
