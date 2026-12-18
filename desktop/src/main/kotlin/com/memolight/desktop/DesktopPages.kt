package com.memolight.desktop

import androidx.compose.foundation.Image
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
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
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import com.memolight.desktop.storage.DesktopSettings
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.runInterruptible

internal val thumbnailDispatcher = Dispatchers.IO.limitedParallelism(2)

internal class TailnetDraft(address: String) {
    var address by mutableStateOf(address)
}

internal class RelayDraft(host: String, port: Int) {
    var host by mutableStateOf(host)
    var port by mutableStateOf(port.toString())
    var key by mutableStateOf("")

    fun save(workspace: DesktopWorkspace) {
        val submitted = Triple(host, port, key)
        workspace.saveRelay(host, port, key) {
            if (submitted == Triple(host, port, key)) key = ""
        }
    }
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
    PageColumn(scroll = scroll) {
        PageTitle("设置")
        CardBlock {
            TaskTitle("Tailscale")
            val changed = tailnet.address != saved.tailnetAddress
            val invalid = changed && DesktopSettings.tailnetHost(tailnet.address) == null
            OutlinedTextField(tailnet.address, { tailnet.address = it.take(255); workspace.clearTailnetFeedback() }, Modifier.fillMaxWidth(),
                label = { Text("此电脑的 Tailscale 地址") }, singleLine = true, enabled = !state.savingTailnet, isError = invalid)
            if (invalid) FieldError("请输入本机的 Tailscale 地址或 .ts.net 域名。")
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Button({ workspace.saveTailnet(tailnet.address) }, enabled = changed && !invalid && !state.savingTailnet) { Text("保存 Tailscale") }
                OutlinedButton({ tailnet.address = saved.tailnetAddress; workspace.clearTailnetFeedback() }, enabled = changed && !state.savingTailnet) { Text("放弃修改") }
            }
            state.tailnetFeedback?.let { Body(it) }
        }
        CardBlock {
            TaskTitle("公网中继")
            val host = DesktopSettings.relayHost(relay.host)
            val port = DesktopSettings.relayPort(relay.port)
            val endpointChanged = host != saved.relayHost || port != saved.relayPort
            val requiresKey = endpointChanged || saved.relayKey.isEmpty()
            val changed = relay.host != saved.relayHost || relay.port != saved.relayPort.toString() || relay.key.isNotEmpty()
            val invalidHost = changed && host == null
            val invalidPort = changed && port == null
            val invalidKey = changed && (requiresKey || relay.key.isNotEmpty()) && !DesktopSettings.RELAY_KEY.matches(relay.key.trim())
            OutlinedTextField(relay.host, { relay.host = it.take(255); workspace.clearRelayFeedback() }, Modifier.fillMaxWidth(),
                label = { Text("中继服务器") }, singleLine = true, enabled = !state.savingRelay, isError = invalidHost)
            if (invalidHost) FieldError("请输入中继服务器的域名或 IP 地址。")
            OutlinedTextField(relay.port, { relay.port = it.take(10); workspace.clearRelayFeedback() }, Modifier.fillMaxWidth(),
                label = { Text("TLS 端口") }, singleLine = true, enabled = !state.savingRelay, isError = invalidPort)
            if (invalidPort) FieldError("请输入 1 到 65535 之间的 TLS 端口。")
            OutlinedTextField(relay.key, { relay.key = it.take(256); workspace.clearRelayFeedback() }, Modifier.fillMaxWidth(),
                visualTransformation = PasswordVisualTransformation(), label = { Text("中继访问密钥") },
                singleLine = true, enabled = !state.savingRelay, isError = invalidKey)
            when {
                invalidKey && relay.key.isEmpty() && saved.relayHost.isNotBlank() ->
                    FieldError("已更改服务器或端口，请重新输入中继访问密钥。")
                invalidKey -> FieldError("请输入 64 位十六进制密钥。")
                relay.key.isEmpty() && !requiresKey -> Body("此电脑已加密保存当前中继的访问密钥。")
            }
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Button({ relay.save(workspace) }, enabled = changed && !state.savingRelay && !invalidHost && !invalidPort && !invalidKey) {
                    Text("保存公网中继")
                }
                OutlinedButton({ relay.host = saved.relayHost; relay.port = saved.relayPort.toString(); relay.key = ""; workspace.clearRelayFeedback() },
                    enabled = changed && !state.savingRelay) { Text("放弃修改") }
            }
            state.relayFeedback?.let { Body(it) }
        }
        CardBlock {
            TaskTitle("接收文件夹")
            var openFailed by remember(saved.folder) { mutableStateOf(false) }
            Body(saved.folder?.toString() ?: "首次接收时选择")
            if (openFailed) Body("无法打开接收文件夹。请检查位置和访问权限。")
            state.folderFeedback?.let { Body(it) }
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                OutlinedButton(chooseFolder, enabled = state.settingsLoaded && !state.savingFolder && !state.checkingFolder && state.devices.none { it.receiving }) {
                    Text("更改文件夹")
                }
                saved.folder?.let { path ->
                    OutlinedButton({ scope.launch { openFailed = !openPath(path) } }) {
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
            NfcFeedback(state, workspace, write = true)
        }
    }
}

@Composable
private fun FieldError(message: String) {
    Text(message, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
}

@Composable
internal fun NfcFeedback(state: WorkspaceState, workspace: DesktopWorkspace, write: Boolean) {
    if (state.nfcWriting != write) return
    state.nfcFeedback?.let { Body(it) }
    if (state.nfcBusy) OutlinedButton(workspace::cancelNfc) { Text("取消等待") }
}

@Composable
internal fun LibraryPage(state: WorkspaceState, workspace: DesktopWorkspace, thumbnails: LibraryThumbnails) {
    val scope = rememberCoroutineScope()
    val grid = rememberLazyGridState()
    val showStatus = state.photos.isEmpty() || state.libraryFeedback != null
    Box(Modifier.fillMaxSize()) {
        LazyVerticalGrid(
            state = grid,
            columns = GridCells.Adaptive(184.dp), modifier = Modifier.fillMaxSize().padding(22.dp),
            horizontalArrangement = Arrangement.spacedBy(12.dp), verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            item(span = { GridItemSpan(maxLineSpan) }) { PageTitle("备份库") }
            if (showStatus) item(span = { GridItemSpan(maxLineSpan) }) {
                CardBlock {
                    Body(when {
                        state.libraryFeedback != null -> state.libraryFeedback
                        state.libraryLoading || (!state.settingsLoaded && state.notice == null) -> "正在读取备份库…"
                        !state.settingsLoaded && state.settings.folder == null -> "无法读取接收位置。请在「设置」重新选择文件夹。"
                        state.settings.folder == null -> "首次接收照片时，可以选择保存位置。"
                        else -> "完成备份后，收到的照片会显示在这里。"
                    })
                    if (state.libraryFeedback != null) OutlinedButton(workspace::refreshLibrary) { Text("重新读取") }
                }
            }
            items(state.photos, key = { it.file.toString() }) { photo ->
                CardBlock {
                    val thumbnail by produceState<ImageBitmap?>(null, photo.file, photo.byteCount) {
                        value = runInterruptible(thumbnailDispatcher) { thumbnails.read(photo.file) }
                    }
                    var failed by remember(photo.file) { mutableStateOf(false) }
                    var opening by remember(photo.file) { mutableStateOf(false) }
                    val preview: () -> Unit = {
                        opening = true
                        scope.launch {
                            failed = !openPath(photo.file)
                            opening = false
                        }
                    }
                    Box(Modifier.fillMaxWidth().aspectRatio(1.25f).clip(RoundedCornerShape(8.dp))
                        .background(MaterialTheme.colorScheme.secondaryContainer)
                        .clickable(enabled = !opening, role = Role.Button, onClickLabel = "预览照片", onClick = preview),
                        contentAlignment = Alignment.Center) {
                        val image = thumbnail
                        if (image != null) Image(image, photo.name, Modifier.fillMaxSize(), contentScale = ContentScale.Fit)
                        else Body(photo.file.toString().substringAfterLast('.').uppercase())
                    }
                    Text(photo.name, style = MaterialTheme.typography.titleSmall, maxLines = 2)
                    Body("${(photo.byteCount + 1023) / 1024} KB")
                    OutlinedButton(onClick = preview, enabled = !opening) {
                        Text(if (failed) "重试打开" else "预览照片")
                    }
                    if (failed) Text("无法打开这张照片。请检查文件和默认查看应用。",
                        Modifier.semantics { liveRegion = LiveRegionMode.Polite })
                }
            }
        }
        PageScrollbar(remember(grid, showStatus) { LibraryScrollbar(grid, if (showStatus) 2 else 1) })
    }
}
