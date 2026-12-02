package com.memolight.android.pairing

import android.Manifest
import kotlin.test.Test
import kotlin.test.assertEquals

class HotspotPermissionsTest {
    @Test
    fun olderAndroidRequestsBothLocationPermissionsWithFineAccessRequired() {
        for (sdk in listOf(29, 31, 32)) {
            val requirements = hotspotPermissions(sdk)
            assertEquals(Manifest.permission.ACCESS_FINE_LOCATION, requirements.required)
            assertEquals(
                listOf(Manifest.permission.ACCESS_COARSE_LOCATION, Manifest.permission.ACCESS_FINE_LOCATION),
                requirements.request,
            )
        }
    }

    @Test
    fun modernAndroidRequestsOnlyNearbyDevices() {
        val requirements = hotspotPermissions(33)
        assertEquals(Manifest.permission.NEARBY_WIFI_DEVICES, requirements.required)
        assertEquals(listOf(Manifest.permission.NEARBY_WIFI_DEVICES), requirements.request)
    }
}
