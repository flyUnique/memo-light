package com.memolight.android.pairing

import android.Manifest
import android.content.Context
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.annotation.MainThread
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow

internal data class HotspotPermissions(val required: String, val request: List<String>)

internal fun hotspotPermissions(sdk: Int): HotspotPermissions {
    if (sdk >= 33) {
        val nearby = Manifest.permission.NEARBY_WIFI_DEVICES
        return HotspotPermissions(nearby, listOf(nearby))
    }
    val fine = Manifest.permission.ACCESS_FINE_LOCATION
    return HotspotPermissions(fine, listOf(Manifest.permission.ACCESS_COARSE_LOCATION, fine))
}

internal sealed interface HotspotState {
    data object Off : HotspotState
    data object Starting : HotspotState
    data object Stopping : HotspotState
    class Active(val name: String, val password: String) : HotspotState
    data class Unavailable(val reason: Reason) : HotspotState

    enum class Reason { NOT_AVAILABLE, CONFLICT, RESTRICTED, PERMISSION, STOPPED }
}

/** Owns one user-started local-only Wi-Fi request. All callbacks use the main thread. */
@MainThread
internal class LocalHotspot(private val context: Context) {
    private val mutableState = MutableStateFlow<HotspotState>(HotspotState.Off)
    val state = mutableState.asStateFlow()
    private var request: WifiManager.LocalOnlyHotspotCallback? = null
    private var reservation: WifiManager.LocalOnlyHotspotReservation? = null

    fun start() {
        if (request != null) return
        val wifi = context.applicationContext.getSystemService(WifiManager::class.java)
        if (wifi == null) {
            fail(HotspotState.Reason.NOT_AVAILABLE)
            return
        }

        val callback = object : WifiManager.LocalOnlyHotspotCallback() {
            override fun onStarted(lease: WifiManager.LocalOnlyHotspotReservation) {
                if (request !== this || mutableState.value == HotspotState.Stopping) {
                    if (request === this) finish(HotspotState.Off)
                    lease.close()
                    return
                }
                val details = credentials(lease)
                if (details == null) {
                    fail(HotspotState.Reason.NOT_AVAILABLE)
                    lease.close()
                    return
                }
                reservation = lease
                mutableState.value = details
            }

            override fun onStopped() {
                if (request === this) fail(HotspotState.Reason.STOPPED)
            }

            override fun onFailed(reason: Int) {
                if (request !== this) return
                fail(when (reason) {
                    ERROR_INCOMPATIBLE_MODE -> HotspotState.Reason.CONFLICT
                    ERROR_TETHERING_DISALLOWED -> HotspotState.Reason.RESTRICTED
                    else -> HotspotState.Reason.NOT_AVAILABLE
                })
            }
        }
        request = callback
        mutableState.value = HotspotState.Starting
        try {
            wifi.startLocalOnlyHotspot(callback, Handler(Looper.getMainLooper()))
        } catch (_: SecurityException) {
            fail(HotspotState.Reason.PERMISSION)
        } catch (_: IllegalStateException) {
            fail(HotspotState.Reason.CONFLICT)
        } catch (_: UnsupportedOperationException) {
            fail(HotspotState.Reason.NOT_AVAILABLE)
        }
    }

    fun stop() {
        when (mutableState.value) {
            HotspotState.Starting -> {
                // The platform hands over a reservation asynchronously. Close it as soon as it arrives.
                mutableState.value = HotspotState.Stopping
            }
            HotspotState.Stopping -> Unit
            else -> finish(HotspotState.Off)
        }
    }

    private fun fail(reason: HotspotState.Reason) {
        val next = if (mutableState.value == HotspotState.Stopping) HotspotState.Off else HotspotState.Unavailable(reason)
        finish(next)
    }

    private fun finish(next: HotspotState) {
        request = null
        val releasing = reservation
        reservation = null
        mutableState.value = next
        releasing?.close()
    }

    @Suppress("DEPRECATION")
    private fun credentials(lease: WifiManager.LocalOnlyHotspotReservation): HotspotState.Active? {
        val (name, password) = if (Build.VERSION.SDK_INT >= 30) {
            val config = lease.softApConfiguration
            config.ssid to config.passphrase
        } else {
            val config = lease.wifiConfiguration ?: return null
            config.SSID?.removeSurrounding("\"") to config.preSharedKey?.removeSurrounding("\"")
        }
        if (name.isNullOrBlank() || password.isNullOrBlank()) return null
        return HotspotState.Active(name, password)
    }
}
