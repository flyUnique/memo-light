package com.memolight.desktop

import java.io.IOException
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.launch

private const val GNOME_INTERFACE = "org.gnome.desktop.interface"
private const val COLOR_SCHEME = "color-scheme"

/** Skiko's Linux portal lookup in the bundled version needs an unversioned D-Bus development library. */
internal fun linuxDarkAppearance(): Flow<Boolean?> = callbackFlow {
    val monitor = try {
        appearanceProcess("monitor").start()
    } catch (_: IOException) {
        close()
        return@callbackFlow
    }
    val watch = launch {
        try {
            trySend(readAppearance())
            monitor.inputStream.bufferedReader().useLines { changes ->
                changes.forEach { change -> trySend(parseAppearance(change.substringAfter(':'))) }
            }
        } catch (_: IOException) {
            // A missing desktop session or schema leaves Compose's default in effect.
        } finally {
            close()
        }
    }
    awaitClose {
        monitor.destroy()
        watch.cancel()
    }
}.flowOn(Dispatchers.IO).distinctUntilChanged()

private fun readAppearance(): Boolean? {
    val query = appearanceProcess("get").start()
    try {
        if (!query.waitFor(2, TimeUnit.SECONDS) || query.exitValue() != 0) return null
        val output = query.inputStream.use { it.readNBytes(64).decodeToString() }
        return parseAppearance(output)
    } finally {
        query.destroy()
    }
}

private fun appearanceProcess(command: String): ProcessBuilder =
    ProcessBuilder("gsettings", command, GNOME_INTERFACE, COLOR_SCHEME)
        .redirectError(ProcessBuilder.Redirect.DISCARD)

private fun parseAppearance(value: String): Boolean? = when (value.trim().removeSurrounding("'")) {
    "prefer-dark" -> true
    "prefer-light" -> false
    else -> null
}
