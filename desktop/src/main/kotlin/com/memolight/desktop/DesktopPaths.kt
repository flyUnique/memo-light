package com.memolight.desktop

import java.nio.file.Files
import java.nio.file.Path

internal data class DesktopPaths(val data: Path, val cache: Path)

internal fun bundledTool(name: String, overrideVariable: String): Path? {
    val installation = Path.of(System.getProperty("java.home")).parent
    return listOfNotNull(
        System.getenv(overrideVariable)?.let(Path::of),
        System.getProperty("compose.application.resources.dir")?.let { Path.of(it, name) },
        installation?.resolve("app/resources/$name"),
        installation?.resolve("app/$name"),
    ).firstOrNull { Files.isRegularFile(it) && Files.isReadable(it) }?.toAbsolutePath()
}

internal fun desktopPaths(
    system: String = System.getProperty("os.name"),
    home: Path = Path.of(System.getProperty("user.home")),
    environment: Map<String, String> = System.getenv(),
): DesktopPaths {
    fun absolute(name: String): Path? = environment[name]?.takeIf(String::isNotBlank)?.let { value ->
        runCatching { Path.of(value) }.getOrNull()?.takeIf(Path::isAbsolute)
    }
    return if (system.equals("Linux", ignoreCase = true)) {
        val data = (absolute("XDG_DATA_HOME") ?: home.resolve(".local/share")).resolve("memolight")
        val cache = (absolute("XDG_CACHE_HOME") ?: home.resolve(".cache")).resolve("memolight")
        DesktopPaths(data, cache)
    } else {
        val data = absolute("LOCALAPPDATA")?.resolve("Memolight") ?: home.resolve(".memolight-desktop")
        DesktopPaths(data, data.resolve("cache"))
    }
}
