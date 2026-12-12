package com.memolight.desktop

import java.awt.Desktop
import java.awt.FileDialog
import java.awt.Frame
import java.awt.Toolkit
import java.awt.datatransfer.StringSelection
import java.io.IOException
import java.nio.charset.StandardCharsets
import java.nio.file.Path
import java.util.Base64
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import javax.swing.JFileChooser
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext

internal suspend fun choosePhotos(owner: Frame): List<Path> = withContext(Dispatchers.Main) {
    FileDialog(owner, "选择照片", FileDialog.LOAD).run {
        isMultipleMode = true
        setFilenameFilter { _, name -> name.substringAfterLast('.').lowercase() in setOf("jpg", "jpeg", "heic", "heif", "png") }
        try {
            isVisible = true
            files.map { it.toPath() }
        } finally {
            dispose()
        }
    }
}

internal suspend fun chooseFolder(owner: Frame): Path? {
    val system = System.getProperty("os.name")
    if (system.startsWith("Windows", ignoreCase = true)) {
        val script = """
            Add-Type -AssemblyName System.Windows.Forms
            [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding(${'$'}false)
            ${'$'}dialog = New-Object System.Windows.Forms.FolderBrowserDialog
            try {
                ${'$'}dialog.Description = '选择接收文件夹'
                if (${'$'}dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
                    [Console]::Write(${'$'}dialog.SelectedPath)
                }
            } finally { ${'$'}dialog.Dispose() }
        """.trimIndent()
        val encoded = Base64.getEncoder().encodeToString(script.toByteArray(StandardCharsets.UTF_16LE))
        return selectFolderWith("powershell.exe", "-NoLogo", "-NoProfile", "-NonInteractive", "-STA", "-EncodedCommand", encoded)
    }
    if (system == "Linux") {
        try {
            return selectFolderWith("zenity", "--file-selection", "--directory", "--title=选择接收文件夹")
        } catch (_: IOException) {
            // AWT development sessions may not have the GNOME dialog installed.
        }
    }
    return withContext(Dispatchers.Main) {
        val chooser = JFileChooser().apply {
            dialogTitle = "选择接收文件夹"
            fileSelectionMode = JFileChooser.DIRECTORIES_ONLY
        }
        if (chooser.showOpenDialog(owner) == JFileChooser.APPROVE_OPTION) chooser.selectedFile.toPath() else null
    }
}

internal fun copyCode(code: String): Boolean = runCatching {
    Toolkit.getDefaultToolkit().systemClipboard.setContents(StringSelection(code), null)
}.isSuccess

internal suspend fun openPath(path: Path): Boolean = withContext(Dispatchers.IO) {
    runCatching {
        val desktop = if (Desktop.isDesktopSupported()) Desktop.getDesktop() else null
        if (desktop?.isSupported(Desktop.Action.OPEN) == true) {
            desktop.open(path.toFile())
            true
        } else {
            if (System.getProperty("os.name") != "Linux") throw IOException("Desktop open unavailable")
            val opener = ProcessBuilder("xdg-open", path.toAbsolutePath().toString())
                .redirectOutput(ProcessBuilder.Redirect.DISCARD)
                .redirectError(ProcessBuilder.Redirect.DISCARD)
                .start()
            !opener.waitFor(5, TimeUnit.SECONDS) || opener.exitValue() == 0
        }
    }.getOrDefault(false)
}

private suspend fun selectFolderWith(vararg command: String): Path? =
    suspendCancellableCoroutine { continuation ->
        val current = AtomicReference<Process?>()
        continuation.invokeOnCancellation { current.getAndSet(null)?.destroy() }
        Dispatchers.IO.dispatch(continuation.context) {
            if (!continuation.isActive) return@dispatch
            try {
                val process = ProcessBuilder(*command).redirectError(ProcessBuilder.Redirect.DISCARD).start()
                current.set(process)
                if (!continuation.isActive) return@dispatch
                val output = process.inputStream.use { it.readNBytes(128 * 1024 + 1) }
                val path = if (output.size <= 128 * 1024 && process.waitFor() == 0) {
                    output.toString(StandardCharsets.UTF_8).removeSuffix("\n").takeIf(String::isNotBlank)?.let(Path::of)
                } else null
                continuation.resume(path)
            } catch (error: Exception) {
                continuation.resumeWithException(error)
            } finally {
                current.getAndSet(null)?.destroy()
            }
        }
    }
