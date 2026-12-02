package com.memolight.android.pairing

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import com.memolight.protocol.LanInvitation
import com.memolight.protocol.PairingException
import com.memolight.protocol.PairingFailure
import java.io.Closeable
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.withTimeoutOrNull

internal class LanPublication(context: Context, private val name: String, private val port: Int) : Closeable {
    private val manager = context.getSystemService(NsdManager::class.java)
    private val registered = CompletableDeferred<Boolean>()
    private var closed = false

    private val listener = object : NsdManager.RegistrationListener {
        override fun onServiceRegistered(info: NsdServiceInfo) {
            // A renamed service would not match the invitation.
            if (!registered.complete(name.equals(info.serviceName, ignoreCase = true))) unregister()
        }

        override fun onRegistrationFailed(info: NsdServiceInfo, error: Int) { registered.complete(false) }
        override fun onServiceUnregistered(info: NsdServiceInfo) = Unit
        override fun onUnregistrationFailed(info: NsdServiceInfo, error: Int) = Unit
    }

    suspend fun start() {
        val info = NsdServiceInfo().apply {
            serviceName = name
            serviceType = LanInvitation.SERVICE_TYPE
            port = this@LanPublication.port
        }
        synchronized(this) {
            if (closed || manager == null) throw PairingException(PairingFailure.NETWORK)
            try { manager.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener) }
            catch (_: IllegalArgumentException) { throw PairingException(PairingFailure.NETWORK) }
            catch (_: SecurityException) { throw PairingException(PairingFailure.NETWORK) }
        }
        if (withTimeoutOrNull(5_000) { registered.await() } != true) throw PairingException(PairingFailure.NETWORK)
    }

    @Synchronized
    override fun close() {
        if (closed) return
        closed = true
        registered.complete(false)
        unregister()
    }

    private fun unregister() {
        try { manager?.unregisterService(listener) }
        catch (_: IllegalArgumentException) { /* Registration has already ended. */ }
        catch (_: SecurityException) { /* Local-network permission may have been revoked. */ }
    }
}
