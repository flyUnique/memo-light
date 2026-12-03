package com.memolight.desktop

import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.toComposeImageBitmap
import com.memolight.desktop.storage.LibraryPhoto
import java.io.IOException
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.attribute.FileTime
import java.util.concurrent.TimeUnit
import javax.imageio.ImageIO

internal class LibraryThumbnails {
    private data class Entry(val file: Path, val bytes: Long, val modified: FileTime)
    private val recent = object : LinkedHashMap<Entry, ImageBitmap?>(48, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<Entry, ImageBitmap?>): Boolean = size > 48
    }

    fun read(photo: LibraryPhoto): ImageBitmap? {
        val modified = runCatching { Files.getLastModifiedTime(photo.file) }.getOrNull() ?: return null
        val entry = Entry(photo.file, photo.byteCount, modified)
        synchronized(recent) { if (recent.containsKey(entry)) return recent[entry] }
        val extension = photo.file.fileName.toString().substringAfterLast('.').lowercase()
        val image = imageThumbnail(photo.file) ?: when (extension) {
            "heic", "heif" -> readHeifThumbnail(photo.file)
            else -> null
        }
        return image.also { synchronized(recent) { recent[entry] = it } }
    }
}

private const val THUMBNAIL_SIZE = 384

private fun imageThumbnail(file: Path): ImageBitmap? = runCatching {
    ImageIO.createImageInputStream(file.toFile())?.use { source ->
        val readers = ImageIO.getImageReaders(source)
        if (!readers.hasNext()) return null
        val reader = readers.next()
        try {
            reader.setInput(source, true, true)
            val width = reader.getWidth(0)
            val height = reader.getHeight(0)
            if (width <= 0 || height <= 0) return null
            val sample = (maxOf(width, height) - 1) / THUMBNAIL_SIZE + 1
            val options = reader.defaultReadParam.apply { setSourceSubsampling(sample, sample, 0, 0) }
            reader.read(0, options).toComposeImageBitmap()
        } finally {
            reader.dispose()
        }
    }
}.getOrNull()

internal fun readHeifThumbnail(file: Path): ImageBitmap? {
    val command = when {
        System.getProperty("os.name").startsWith("Windows", ignoreCase = true) -> {
            val helper = bundledTool("NearbyBridge.exe", "MEMOLIGHT_WINDOWS_NEARBY_HELPER") ?: return null
            listOf(helper.toString(), "thumbnail")
        }
        System.getProperty("os.name") == "Linux" && Files.isExecutable(Path.of("/usr/bin/heif-thumbnailer")) ->
            listOf("/usr/bin/heif-thumbnailer", "-s", THUMBNAIL_SIZE.toString())
        else -> return null
    }
    val output = try { Files.createTempFile("memolight-thumbnail-", ".png") } catch (_: IOException) { return null }
    var process: Process? = null
    try {
        process = ProcessBuilder(command + listOf(file.toAbsolutePath().toString(), output.toString()))
            .redirectOutput(ProcessBuilder.Redirect.DISCARD)
            .redirectError(ProcessBuilder.Redirect.DISCARD).start()
        process.outputStream.close()
        if (!process.waitFor(8, TimeUnit.SECONDS) || process.exitValue() != 0) return null
        if (Files.size(output) !in 1..(2L * 1024 * 1024)) return null
        return imageThumbnail(output)
    } catch (_: IOException) {
        return null
    } finally {
        try {
            if (process?.isAlive == true) process.destroyForcibly().waitFor(1, TimeUnit.SECONDS)
        } finally {
            runCatching { Files.deleteIfExists(output) }
        }
    }
}
