package com.memolight.android.pairing

import java.net.InetSocketAddress
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout

class DeviceDiscoveryTest {
    private val endpoint = InetSocketAddress("192.168.0.4", 49152)

    @Test
    fun resolvesTheExactNameOnceMoreWhenNoAnnouncementArrives() = runBlocking {
        val lookups = mutableListOf<String>()
        val result = withTimeout(3_000) {
            resolveLanEndpoint(CompletableDeferred(), "named") { service ->
                lookups.add(service)
                if (lookups.size == 2) endpoint else null
            }
        }
        assertEquals(endpoint, result)
        assertEquals(listOf("named", "named"), lookups)
    }

    @Test
    fun lateAnnouncementIsConsumedAfterTheSpeculativeLookupFinishes() = runBlocking {
        val announced = CompletableDeferred<String?>()
        val lookups = mutableListOf<String>()
        val result = withTimeout(3_000) {
            resolveLanEndpoint(announced, "named") { service ->
                lookups.add(service)
                if (service == "named") {
                    announced.complete("advertised")
                    null
                } else endpoint
            }
        }
        assertEquals(endpoint, result)
        assertEquals(listOf("named", "advertised"), lookups)
    }

    @Test
    fun cancellationBeforeTheFirstLookupDoesNotResolveAStaleService() = runBlocking {
        val announced = CompletableDeferred<String?>()
        assertFailsWith<TimeoutCancellationException> {
            withTimeout(40) { resolveLanEndpoint(announced, "named") { error("Cancelled lookup") } }
        }
        Unit
    }
}
