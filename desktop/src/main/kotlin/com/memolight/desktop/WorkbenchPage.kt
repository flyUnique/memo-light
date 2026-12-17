package com.memolight.desktop

import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Checkbox
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.memolight.protocol.BatchProgress
import com.memolight.protocol.PairingChannel
import com.memolight.protocol.PhotoFailure
import com.memolight.protocol.PhotoStage
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

@OptIn(androidx.compose.foundation.layout.ExperimentalLayoutApi::class)
@Composable
internal fun WorkbenchPage(
    state: WorkspaceState,
    workspace: DesktopWorkspace,
    chooseFolder: () -> Unit,
    choosePhotos: () -> Unit,
    copyInvitation: (String) -> Boolean = ::copyCode,
    revealDevice: Int? = null,
    opened: () -> Unit = {},
    thumbnails: LibraryThumbnails = remember { LibraryThumbnails() },
) {
    val request = state.incoming?.takeIf { state.viewedRequest === it }
    val requestView = remember { BringIntoViewRequester() }
    val deviceView = remember { BringIntoViewRequester() }
    var requestPlaced by remember(request) { mutableStateOf(false) }
    var devicePlaced by remember(revealDevice) { mutableStateOf(false) }
    LaunchedEffect(revealDevice, devicePlaced) {
        if (revealDevice != null && devicePlaced) {
            deviceView.bringIntoView()
            opened()
        }
    }
    val scope = rememberCoroutineScope()
    state.review?.let { review ->
        AlertDialog(
            onDismissRequest = { workspace.cancelReview(review) },
            title = { Text("核对上次选片") },
            text = {
                Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("上次有照片未能读取。请确认选片未变，或重新选择照片。")
                    Body("发送给" + review.targets.joinToString("、") { state.label(it.id) })
                    if (review.targets.any(DeviceState::browser)) WebTransferHint(review.selection)
                    SelectionPreview(review.selection, thumbnails)
                }
            },
            confirmButton = { Button({ workspace.confirmReview(review) }) { Text("确认发送") } },
            dismissButton = { TextButton({ workspace.cancelReview(review) }) { Text("取消") } },
        )
    }
    var outOfView by remember(request) { mutableStateOf(false) }
    Column(Modifier.fillMaxSize()) {
        if (request != null && outOfView) {
            IncomingRequestBanner(request, state.label(request.id)) {
                scope.launch { requestView.bringIntoView() }
            }
        }
        Column(
            Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(22.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            PageTitle("工作台")
            CardBlock {
                Body(if (state.devices.any { it.connected }) "下次配对渠道" else "接入渠道")
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    val confirmation = state.pairing?.phase in setOf(PairingPhase.CONFIRMING, PairingPhase.APPROVING)
                    for (channel in PairingChannel.entries) FilterChip(
                        selected = state.selectedChannel == channel,
                        onClick = { workspace.setChannel(channel) },
                        enabled = !confirmation && (channel != PairingChannel.BLUETOOTH || state.nearbyAvailable),
                        label = { Text(channel.label) },
                    )
                }
                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                Body("本机接收位置  ${state.settings.folder ?: "首次接收时选择"}")
                if (state.folderUnavailable && state.incoming == null) state.folderFeedback?.let { Body(it) }
            }
            if (request != null) {
                LaunchedEffect(request, requestPlaced) {
                    if (requestPlaced) requestView.bringIntoView()
                }
                val visibleHeight = with(LocalDensity.current) { 72.dp.roundToPx() }
                CardBlock(Modifier.bringIntoViewRequester(requestView).onGloballyPositioned {
                    requestPlaced = true
                    outOfView = it.boundsInRoot().height < minOf(it.size.height, visibleHeight)
                }) {
                    TaskTitle("确认接收 ${request.count} 张照片")
                    Text("来自${state.label(request.id)}，确认后保存到本机备份库。超时将断开连接。")
                    val remaining = ReviewTime(request)
                    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        if (state.settings.folder == null || state.folderUnavailable) {
                            OutlinedButton(chooseFolder, enabled = state.settingsLoaded && !state.savingFolder && remaining > 0) { Text("选择接收文件夹") }
                        }
                        if (state.folderUnavailable) {
                            OutlinedButton(workspace::refreshLibrary, enabled = !state.libraryLoading && !state.savingFolder && remaining > 0) {
                                Text("重新检查接收位置")
                            }
                        }
                        Button({ workspace.decide(request, true) }, enabled = remaining > 0 && state.settings.folder != null &&
                            !state.folderUnavailable && !state.savingFolder && !state.checkingFolder && !state.libraryLoading) {
                            Text("确认接收")
                        }
                        OutlinedButton({ workspace.decide(request, false) }, enabled = remaining > 0) { Text("拒绝本批") }
                    }
                    state.folderFeedback?.let { Body(it) }
                }
            }
            state.notice?.let { message ->
                CardBlock { Text(message, color = MaterialTheme.colorScheme.onSurface) }
            }
            state.pairing?.let { PairingCard(it, state, workspace, copyInvitation) }
            if (state.devices.isNotEmpty()) {
                CardBlock {
                    FlowRow(
                        Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween,
                        verticalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        Box(Modifier.heightIn(min = 40.dp), contentAlignment = Alignment.CenterStart) { TaskTitle("已配对设备") }
                        OutlinedButton({ workspace.beginPairing() }, enabled = state.canAdd) { Text("添加设备") }
                    }
                    if (state.atCapacity) Body("已连接 8 台设备。请先断开一台设备，再添加或重新配对。")
                    for (device in state.devices) key(device.id) {
                        HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                        DeviceRow(device, state, workspace, thumbnails,
                            if (device.id == revealDevice) Modifier.bringIntoViewRequester(deviceView)
                                .onGloballyPositioned { devicePlaced = true } else Modifier)
                    }
                }
            }
            if (state.devices.any { it.connected }) {
                CardBlock {
                    val selection = state.selection
                    val targets = state.selected
                    val sendingToWeb = targets.any(DeviceState::browser)
                    TaskTitle(when {
                        selection != null -> "已选 ${selection.files.size} 张 · 发给 ${targets.size} 台设备"
                        sendingToWeb -> "选择要发送的照片"
                        else -> "选择要备份的照片"
                    })
                    Body("支持 JPEG、HEIC、PNG 静态照片。")
                    if (sendingToWeb) WebTransferHint(selection)
                    if (selection != null) {
                        SelectionPreview(selection, thumbnails)
                        if (targets.isEmpty()) Body("请勾选接收设备。")
                        else Body(targets.joinToString("、", transform = state::shortId))
                        if (state.blocked.isNotEmpty()) {
                            val targets = state.blocked.joinToString("、", transform = state::shortId)
                            Body("设备 $targets 正忙。请等设备空闲后再发送，或取消勾选该设备。")
                        }
                    }
                    if (state.preparingSelection) Body("正在整理选片…")
                    else if (!state.canChoose) Body("设备都在忙，请等一台设备空闲后再选择照片。")
                    state.selectionFeedback?.let { Body(it) }
                    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        if (selection != null) {
                            Button({ workspace.send(state) }, enabled = state.canSend) { Text("发送照片") }
                            OutlinedButton(choosePhotos, enabled = state.canChoose) { Text("重新选择") }
                        } else Button(choosePhotos, enabled = state.canChoose) { Text("选择照片") }
                    }
                }
            }
        }
    }
}

@Composable
private fun WebTransferHint(selection: DesktopSelection?) {
    Body("网页最多暂存 500 张，共 128 MiB。请在刷新或关闭网页前下载保存。")
    if (selection?.mayExceedWebLimit == true) {
        Body("本批可能超出网页暂存上限。请分批发送，或取消勾选网页设备。")
    }
}

@OptIn(androidx.compose.foundation.layout.ExperimentalLayoutApi::class)
@Composable
private fun DeviceRow(
    device: DeviceState,
    state: WorkspaceState,
    workspace: DesktopWorkspace,
    thumbnails: LibraryThumbnails,
    header: Modifier,
) {
    val reconnect = remember { FocusRequester() }
    var restoringFocus by remember { mutableStateOf(false) }
    val reviewing = state.incoming?.id == device.id
    var managing by remember(device.id, state.incoming) { mutableStateOf(false) }
    val label = state.label(device.id)
    val pending = device.waiting
    val active = pending || device.sending || device.receiving
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        FlowRow(
            header.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(18.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Checkbox(
                    device.selected, { workspace.toggleDevice(device.id) },
                    modifier = Modifier.semantics { contentDescription = "选择${label}接收照片" },
                    enabled = device.connected,
                )
                Column {
                    Text(label, fontWeight = FontWeight.SemiBold)
                    Body(if (reviewing) "待确认接收" else device.phase.title)
                }
            }
            if (device.connected) {
                val action = when {
                    reviewing -> if (managing) "收起操作" else "管理连接"
                    pending -> "取消等待并断开"
                    active -> "中止并断开"
                    else -> "断开连接"
                }
                OutlinedButton({
                    if (reviewing) managing = !managing else {
                        restoringFocus = true
                        workspace.disconnect(device.id)
                    }
                }, Modifier.semantics { contentDescription = "$action · $label" }) { Text(action) }
            } else FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                val enabled = state.canReconnect
                OutlinedButton({ workspace.beginPairing(device.id) }, Modifier.focusRequester(reconnect)
                    .semantics { contentDescription = "重新配对 · $label" }, enabled = enabled) { Text("重新配对") }
                TextButton({ workspace.remove(device.id) }, Modifier.semantics { contentDescription = "移除$label" },
                    enabled = state.pairing?.replacement != device.id) { Text("移除设备") }
                LaunchedEffect(Unit) {
                    if (restoringFocus && enabled) reconnect.requestFocus()
                    restoringFocus = false
                }
            }
        }
        if (reviewing && managing) {
            Body("拒绝本批会保留连接。断开后需重新配对。")
            OutlinedButton({
                if (workspace.state.value.incoming === state.incoming) {
                    restoringFocus = true
                    workspace.disconnect(device.id)
                }
            }) { Text("取消等待并断开") }
        }
        if (active) Body(if (device.sending && device.sentToBrowser)
            "断开后仍可在浏览器下载已接收的照片。继续发送需重新配对。"
            else "已保存的照片会保留，断开后需重新配对才能继续。")
        if (device.sending) Body("勾选只影响下一批，当前任务会继续。")
        device.sent?.let { progress ->
            val target = device.sentTo ?: device.label
            Body("${if (device.sending) "正在发送" else "上次发送"} · $target · ${progress.total} 张")
            device.lastSelection?.let { SelectionPreview(it, thumbnails, progress.failedIndices) }
            Counts(progress, receiving = false, active = device.sending, notice = device.sendOutcome,
                browser = device.sentToBrowser)
            if (device.connected && !device.sending && device.lastSelection != null) {
                val action = if (device.repeat) "重发同一批" else "重试这一批"
                if (device.browser && !device.sentToBrowser) WebTransferHint(device.lastSelection)
                OutlinedButton({ workspace.retry(device) }, Modifier.semantics { contentDescription = "$action · $label" },
                    enabled = state.canRetry(device)) { Text(action) }
                if (device.repeat && !device.selected) Body("请先勾选该设备，再重发同一批。")
            }
        }
        if (!reviewing && device.declined && device.phase != DevicePhase.DECLINED) Body("最近一次接收请求已拒绝。")
        device.received?.let { progress ->
            Body("${if (device.receiving) "正在接收" else "上次接收"} · ${device.receivedFrom ?: device.label} · ${progress.total} 张")
            Counts(progress, receiving = true, active = device.receiving,
                notice = if (device.receiveInterrupted && progress.remaining == 0) "本批接收已中断，已保存的照片会保留。" else null)
            if (!device.receiving && progress.stored + progress.skipped > 0) {
                OutlinedButton({ workspace.navigate(Page.LIBRARY) }) { Text("打开备份库") }
            }
        }
    }
}

@Composable
private fun Counts(progress: BatchProgress, receiving: Boolean, active: Boolean, notice: String? = null, browser: Boolean = false) {
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        if (!active) Text(notice ?: progress.outcome, fontWeight = FontWeight.SemiBold)
        val stage = when (progress.stage) {
            PhotoStage.PREPARING -> "正在准备原件"
            PhotoStage.CHECKING -> if (browser) "正在检查网页已接收的照片" else "正在检查已有备份"
            PhotoStage.TRANSFERRING -> if (receiving) "正在接收当前照片" else "正在发送当前照片"
            PhotoStage.FINALIZING -> when {
                browser -> "等待网页校验"
                receiving -> "正在校验保存"
                else -> "等待接收端保存"
            }
            null -> null
        }
        stage?.let { Body(it) }
        if (progress.byteCount > 0) {
            Body("${progress.bytes / 1024} / ${progress.byteCount / 1024} KB")
            LinearProgressIndicator({ (progress.bytes.toDouble() / progress.byteCount).toFloat().coerceIn(0f, 1f) }, Modifier.fillMaxWidth())
        }
        if (progress.total > 0) {
            Body("已处理 ${progress.completed} / ${progress.total}")
            LinearProgressIndicator({ (progress.completed.toFloat() / progress.total).coerceIn(0f, 1f) }, Modifier.fillMaxWidth())
        }
        val results = if (browser) "网页收到 ${progress.stored} 张 · 网页已有 ${progress.skipped} 张"
            else "新增 ${progress.stored} 张 · 已备份 ${progress.skipped} 张"
        Body("$results · 失败 ${progress.failed} 张 · 未完成 ${progress.remaining} 张")
        if (!active) {
            if (browser && progress.stored + progress.skipped > 0) {
                Body("网页已校验收到的照片。请在刷新或关闭网页前下载保存。")
            }
            progress.failures.forEach { failure ->
                Body(when (failure) {
                    PhotoFailure.SOURCE -> if (receiving) "请对方检查原件并重新选择照片。" else "无法读取原件，请检查权限并重新选择照片。"
                    PhotoFailure.CHANGED -> "原件已变化，请重新选择照片。"
                    PhotoFailure.STAGING -> "请检查本机可用空间和临时文件夹权限后重试。"
                    PhotoFailure.INTEGRITY -> "照片校验失败，请重新发送。"
                    PhotoFailure.UNSUPPORTED -> "照片格式不可用，请选择 JPEG、HEIC 或 PNG 静态照片。"
                    PhotoFailure.CORRUPT -> "接收端已有副本异常，已保留原文件。请检查备份库。"
                    PhotoFailure.STORAGE -> if (browser) "网页暂存空间不足。请先下载照片并清空暂存，再重试这一批。批次过大时，请分批发送或改用客户端。"
                        else "请检查接收端的可用空间和文件夹权限。"
                    PhotoFailure.LIBRARY -> "备份库版本不兼容，请在接收端选择其他文件夹。"
                    PhotoFailure.REJECTED -> "照片未保存，请检查原件和接收位置后重试。"
                })
            }
        }
    }
}

@Composable
internal fun ReviewTime(request: Incoming): Long {
    val remaining by produceState(request.secondsLeft(), request) {
        do {
            value = request.secondsLeft()
            if (value == 0L) break
            delay(500L)
        } while (true)
    }
    Body("剩余 ${remaining / 60} 分 ${remaining % 60} 秒")
    if (remaining <= 15) Text("到期将断开连接，请及时确认或拒绝。", Modifier.semantics { liveRegion = LiveRegionMode.Polite })
    return remaining
}

@Composable
internal fun CardBlock(modifier: Modifier = Modifier, content: @Composable () -> Unit) {
    Surface(modifier.fillMaxWidth(), shape = RoundedCornerShape(16.dp), color = MaterialTheme.colorScheme.surface) {
        Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(9.dp)) { content() }
    }
}

@Composable
internal fun PageTitle(value: String) {
    Text(value, style = MaterialTheme.typography.headlineMedium, fontWeight = FontWeight.Bold)
}

@Composable
internal fun TaskTitle(value: String) {
    Text(value, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
}

@Composable
internal fun Body(value: String) {
    Text(value, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
}
