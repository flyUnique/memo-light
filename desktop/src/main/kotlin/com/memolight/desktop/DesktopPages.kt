package com.memolight.desktop

import androidx.compose.foundation.Image
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.toComposeImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import com.memolight.desktop.storage.LibraryPhoto
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.attribute.FileTime
import javax.imageio.ImageIO
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal class TailnetDraft(address: String) {
    var address by mutableStateOf(address)
}

internal class RelayDraft(host: String, port: Int) {
    var host by mutableStateOf(host)
    var port by mutableStateOf(port.toString())
    var key by mutableStateOf("")
}

@OptIn(androidx.compose.foundation.layout.ExperimentalLayoutApi::class)
@Composable
internal fun SettingsPage(
    state: WorkspaceState,
    workspace: DesktopWorkspace,
    tailnet: TailnetDraft,
    relay: RelayDraft,
    chooseFolder: () -> Unit,
    scroll: ScrollState,
) {
    val saved = state.settings
    val scope = rememberCoroutineScope()
    LaunchedEffect(state.relayFeedback) {
        if (state.relayFeedback == "已保存公网中继") relay.key = ""
    }
    Column(Modifier.fillMaxSize().verticalScroll(scroll).padding(22.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp)) {
        PageTitle("设置")
        CardBlock {
            TaskTitle("Tailscale")
            OutlinedTextField(tailnet.address, { tailnet.address = it.take(255) }, Modifier.fillMaxWidth(),
                label = { Text("此电脑的 Tailscale 地址") }, singleLine = true, enabled = !state.savingTailnet)
            val changed = tailnet.address != saved.tailnetAddress
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Button({ workspace.saveTailnet(tailnet.address) }, enabled = changed && !state.savingTailnet) { Text("保存 Tailscale") }
                OutlinedButton({ tailnet.address = saved.tailnetAddress }, enabled = changed && !state.savingTailnet) { Text("放弃修改") }
            }
            state.tailnetFeedback?.let { Body(it) }
        }
        CardBlock {
            TaskTitle("公网中继")
            OutlinedTextField(relay.host, { relay.host = it.take(255) }, Modifier.fillMaxWidth(),
                label = { Text("中继服务器") }, singleLine = true, enabled = !state.savingRelay)
            OutlinedTextField(relay.port, { relay.port = it.filter(Char::isDigit).take(5) }, Modifier.width(128.dp),
                label = { Text("TLS 端口") }, singleLine = true, enabled = !state.savingRelay)
            OutlinedTextField(relay.key, { relay.key = it.take(256) }, Modifier.fillMaxWidth(), visualTransformation = PasswordVisualTransformation(),
                label = { Text("中继访问密钥") }, singleLine = true, enabled = !state.savingRelay)
            if (saved.relayKey.isNotEmpty()) Body("此电脑已加密保存当前中继的访问密钥。")
            val changed = relay.host != saved.relayHost || relay.port != saved.relayPort.toString() || relay.key.isNotBlank()
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Button({ workspace.saveRelay(relay.host, relay.port, relay.key) }, enabled = changed && !state.savingRelay) {
                    Text("保存公网中继")
                }
                OutlinedButton({ relay.host = saved.relayHost; relay.port = saved.relayPort.toString(); relay.key = "" },
                    enabled = changed && !state.savingRelay) { Text("放弃修改") }
            }
            state.relayFeedback?.let { Body(it) }
        }
        CardBlock {
            TaskTitle("接收文件夹")
            Body(saved.folder?.toString() ?: "尚未选择")
            state.folderFeedback?.let { Body(it) }
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedButton(chooseFolder, enabled = !state.savingFolder && state.devices.none { it.receiving }) {
                    Text("更改文件夹")
                }
                saved.folder?.let { path ->
                    OutlinedButton({ scope.launch { if (!openPath(path)) workspace.show("无法打开接收文件夹。") } }) {
                        Text("在文件管理器查看")
                    }
                }
            }
        }
        CardBlock {
            TaskTitle("NFC")
            Body(if (state.nfcAvailable) "空白可写标签可用于打开附近设备列表。" else "未检测到兼容的 NFC 读卡器。")
            OutlinedButton({ workspace.useNfc(true) }, enabled = state.nfcAvailable && !state.nfcBusy) {
                Text("写入 NFC 标签")
            }
            state.notice?.let { Body(it) }
        }
    }
}

@Composable
internal fun LibraryPage(state: WorkspaceState, workspace: DesktopWorkspace, thumbnails: LibraryThumbnails) {
    val scope = rememberCoroutineScope()
    LazyVerticalGrid(
        columns = GridCells.Adaptive(184.dp), modifier = Modifier.fillMaxSize().padding(22.dp),
        horizontalArrangement = Arrangement.spacedBy(12.dp), verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        item(span = { GridItemSpan(maxLineSpan) }) { PageTitle("备份库") }
        if (state.photos.isEmpty() || state.libraryFeedback != null) item(span = { GridItemSpan(maxLineSpan) }) {
            CardBlock {
                Body(when {
                    state.libraryFeedback != null -> state.libraryFeedback
                    state.libraryLoading -> "正在读取备份库…"
                    state.settings.folder == null -> "首次接收照片时，可以选择保存位置。"
                    else -> "完成备份后，收到的照片会显示在这里。"
                })
                if (state.libraryFeedback != null) OutlinedButton(workspace::refreshLibrary) { Text("重新读取") }
            }
        }
        items(state.photos, key = { it.file.toString() }) { photo ->
            CardBlock {
                val thumbnail by produceState<ImageBitmap?>(null, photo.file, photo.byteCount) {
                    value = withContext(Dispatchers.IO) { thumbnails.read(photo) }
                }
                Box(Modifier.fillMaxWidth().aspectRatio(1.5f).clip(RoundedCornerShape(8.dp))
                    .background(MaterialTheme.colorScheme.secondaryContainer), contentAlignment = Alignment.Center) {
                    val image = thumbnail
                    if (image != null) Image(image, photo.name, Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
                    else Body(photo.file.toString().substringAfterLast('.').uppercase())
                }
                Text(photo.name, style = MaterialTheme.typography.titleSmall, maxLines = 2)
                Body("${(photo.byteCount + 1023) / 1024} KB")
                OutlinedButton({ scope.launch { if (!openPath(photo.file)) workspace.show("无法打开这张照片。") } }) {
                    Text("打开照片")
                }
            }
        }
        state.notice?.let { message -> item(span = { GridItemSpan(maxLineSpan) }) { Body(message) } }
    }
}

internal class LibraryThumbnails {
    private data class Entry(val file: Path, val bytes: Long, val modified: FileTime)
    private val recent = object : LinkedHashMap<Entry, ImageBitmap?>(48, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<Entry, ImageBitmap?>): Boolean = size > 48
    }

    fun read(photo: LibraryPhoto): ImageBitmap? {
        val modified = runCatching { Files.getLastModifiedTime(photo.file) }.getOrNull() ?: return null
        val entry = Entry(photo.file, photo.byteCount, modified)
        synchronized(recent) { if (recent.containsKey(entry)) return recent[entry] }
        return thumbnail(photo).also { image -> synchronized(recent) { recent[entry] = image } }
    }
}

private fun thumbnail(photo: LibraryPhoto): ImageBitmap? = runCatching {
    ImageIO.createImageInputStream(photo.file.toFile())?.use { source ->
        val readers = ImageIO.getImageReaders(source)
        if (!readers.hasNext()) return null
        val reader = readers.next()
        try {
            reader.setInput(source, true, true)
            val width = reader.getWidth(0)
            val height = reader.getHeight(0)
            if (width <= 0 || height <= 0) return null
            val sample = (maxOf(width, height) / 384).coerceAtLeast(1)
            val options = reader.defaultReadParam.apply { setSourceSubsampling(sample, sample, 0, 0) }
            reader.read(0, options).toComposeImageBitmap()
        } finally {
            reader.dispose()
        }
    }
}.getOrNull()
