package com.memolight.windows

import java.awt.Desktop
import java.awt.FileDialog
import java.awt.Frame
import java.awt.Toolkit
import java.awt.datatransfer.StringSelection
import java.nio.charset.StandardCharsets
import java.nio.file.Path
import java.util.Base64
import javax.swing.JFileChooser
import kotlinx.coroutines.Dispatchers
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
    if (System.getProperty("os.name").startsWith("Windows", ignoreCase = true)) {
        return withContext(Dispatchers.IO) {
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
            val process = ProcessBuilder("powershell.exe", "-NoLogo", "-NoProfile", "-NonInteractive", "-STA",
                "-EncodedCommand", encoded).redirectError(ProcessBuilder.Redirect.DISCARD).start()
            try {
                val selected = process.inputStream.bufferedReader(StandardCharsets.UTF_8).use { it.readText() }
                if (process.waitFor() == 0 && selected.isNotBlank()) Path.of(selected) else null
            } finally {
                if (process.isAlive) process.destroy()
            }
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
    runCatching { Desktop.getDesktop().open(path.toFile()) }.isSuccess
}
