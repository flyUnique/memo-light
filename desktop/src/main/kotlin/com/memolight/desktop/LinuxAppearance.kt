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
private const val TEXT_SCALE = "text-scaling-factor"

internal data class LinuxAppearance(val dark: Boolean? = null, val fontScale: Float? = null)

/** Watches GNOME appearance settings for the lifetime of the desktop window. */
internal fun linuxAppearance(): Flow<LinuxAppearance> = callbackFlow {
    val monitor = try {
        appearanceProcess("monitor").start()
    } catch (_: IOException) {
        close()
        return@callbackFlow
    }
    val watch = launch {
        try {
            var appearance = LinuxAppearance(
                dark = parseColorScheme(readAppearanceSetting(COLOR_SCHEME)),
                fontScale = parseTextScale(readAppearanceSetting(TEXT_SCALE)),
            )
            trySend(appearance)
            monitor.inputStream.bufferedReader().useLines { changes ->
                changes.forEach { change ->
                    val value = change.substringAfter(':').trim()
                    appearance = when (change.substringBefore(':')) {
                        COLOR_SCHEME -> appearance.copy(dark = parseColorScheme(value))
                        TEXT_SCALE -> appearance.copy(fontScale = parseTextScale(value))
                        else -> return@forEach
                    }
                    trySend(appearance)
                }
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

private fun readAppearanceSetting(key: String): String? {
    val query = appearanceProcess("get", key).start()
    try {
        if (!query.waitFor(2, TimeUnit.SECONDS) || query.exitValue() != 0) return null
        return query.inputStream.use { it.readNBytes(64).decodeToString().trim() }
    } finally {
        query.destroy()
    }
}

private fun appearanceProcess(command: String, vararg keys: String): ProcessBuilder =
    ProcessBuilder("gsettings", command, GNOME_INTERFACE, *keys)
        .redirectError(ProcessBuilder.Redirect.DISCARD)

private fun parseColorScheme(value: String?): Boolean? = when (value?.removeSurrounding("'")) {
    "prefer-dark" -> true
    "prefer-light" -> false
    else -> null
}

private fun parseTextScale(value: String?): Float? =
    value?.toFloatOrNull()?.takeIf { it.isFinite() && it > 0f }
