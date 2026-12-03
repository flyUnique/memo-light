package com.memolight.desktop

import java.nio.file.Path
import kotlin.test.Test
import kotlin.test.assertEquals

class DesktopPathsTest {
    private val home = Path.of(System.getProperty("user.home")).resolve("fixture")

    @Test
    fun ubuntuKeepsPersistentDataAndTemporarySnapshotsInTheirXdgDirectories() {
        val persistent = home.resolve("persistent")
        val scratch = home.resolve("scratch")
        val locations = desktopPaths("Linux", home, mapOf(
            "XDG_DATA_HOME" to persistent.toString(),
            "XDG_CACHE_HOME" to scratch.toString(),
        ))
        assertEquals(persistent.resolve("memolight"), locations.data)
        assertEquals(scratch.resolve("memolight"), locations.cache)
    }

    @Test
    fun relativeXdgValuesFallBackToTheUserHomeAndWindowsKeepsItsExistingDirectory() {
        val ubuntu = desktopPaths("Linux", home, mapOf("XDG_DATA_HOME" to "relative", "XDG_CACHE_HOME" to ""))
        assertEquals(home.resolve(".local/share/memolight"), ubuntu.data)
        assertEquals(home.resolve(".cache/memolight"), ubuntu.cache)
        val local = home.resolve("Local")
        val windows = desktopPaths("Windows 11", home, mapOf("LOCALAPPDATA" to local.toString()))
        assertEquals(local.resolve("Memolight"), windows.data)
        assertEquals(windows.data.resolve("cache"), windows.cache)
    }
}
