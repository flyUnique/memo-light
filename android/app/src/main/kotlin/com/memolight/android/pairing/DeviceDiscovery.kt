package com.memolight.android.pairing

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import com.memolight.protocol.LanInvitation
import com.memolight.protocol.NearbyOffer
import com.memolight.protocol.PairingException
import com.memolight.protocol.PairingFailure
import java.net.InetSocketAddress
import java.time.Duration
import java.time.Instant
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull

internal class DeviceDiscovery(context: Context) {
    private val manager = context.getSystemService(NsdManager::class.java)

    suspend fun find(invitation: LanInvitation): InetSocketAddress =
        find(invitation.serviceName, invitation.expiresAt)

    suspend fun find(offer: NearbyOffer): InetSocketAddress = find(offer.serviceName, offer.expiresAt)

    private suspend fun find(serviceName: String, expiresAt: Instant): InetSocketAddress {
        val available = Duration.between(Instant.now(), expiresAt)
        if (available.isNegative || available.isZero) throw PairingException(PairingFailure.EXPIRED)
        val service = manager ?: throw PairingException(PairingFailure.NETWORK)
        val budget = minOf(15_000, available.toMillis())
        return withTimeoutOrNull(budget) { discover(service, serviceName) }
            ?: run {
                if (expiresAt <= Instant.now()) throw PairingException(PairingFailure.EXPIRED)
                throw PairingException(PairingFailure.NETWORK)
            }
    }

    // This resolver covers API 29. Discovery and callbacks are limited to one invitation.
    @Suppress("DEPRECATION")
    private suspend fun discover(manager: NsdManager, serviceName: String): InetSocketAddress =
        suspendCancellableCoroutine { continuation ->
            val finished = AtomicBoolean()
            val resolving = AtomicBoolean()
            val listener = object : NsdManager.DiscoveryListener {
                private fun stop() {
                    try { manager.stopServiceDiscovery(this) }
                    catch (_: IllegalArgumentException) { /* Discovery has already stopped. */ }
                    catch (_: SecurityException) { /* The permission may have been revoked. */ }
                }

                private fun fail() {
                    if (finished.compareAndSet(false, true)) {
                        stop()
                        continuation.resumeWithException(PairingException(PairingFailure.NETWORK))
                    }
                }

                override fun onDiscoveryStarted(type: String) {
                    if (finished.get()) stop()
                }

                override fun onServiceFound(info: NsdServiceInfo) {
                    if (!info.serviceName.equals(serviceName, ignoreCase = true) || finished.get()) return
                    if (!resolving.compareAndSet(false, true)) return
                    try {
                        manager.resolveService(info, object : NsdManager.ResolveListener {
                            override fun onResolveFailed(info: NsdServiceInfo, code: Int) = fail()

                            override fun onServiceResolved(info: NsdServiceInfo) {
                                val address = info.host
                                if (address == null || info.port !in 1..65535) {
                                    fail()
                                } else if (finished.compareAndSet(false, true)) {
                                    stop()
                                    continuation.resume(InetSocketAddress(address, info.port))
                                }
                            }
                        })
                    } catch (_: IllegalArgumentException) { fail() }
                    catch (_: SecurityException) { fail() }
                }

                override fun onStartDiscoveryFailed(type: String, code: Int) = fail()
                override fun onStopDiscoveryFailed(type: String, code: Int) = fail()
                override fun onServiceLost(info: NsdServiceInfo) = Unit
                override fun onDiscoveryStopped(type: String) = Unit
            }
            continuation.invokeOnCancellation {
                if (finished.compareAndSet(false, true)) {
                    try { manager.stopServiceDiscovery(listener) }
                    catch (_: IllegalArgumentException) { /* Discovery has already stopped. */ }
                    catch (_: SecurityException) { /* The permission may have been revoked. */ }
                }
            }
            try {
                if (!finished.get()) manager.discoverServices(LanInvitation.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener)
            } catch (_: IllegalArgumentException) {
                if (finished.compareAndSet(false, true)) continuation.resumeWithException(PairingException(PairingFailure.NETWORK))
            } catch (_: SecurityException) {
                if (finished.compareAndSet(false, true)) continuation.resumeWithException(PairingException(PairingFailure.NETWORK))
            }
        }
}
