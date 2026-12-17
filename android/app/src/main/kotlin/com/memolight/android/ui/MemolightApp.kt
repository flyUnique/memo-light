package com.memolight.android.ui

import android.content.ActivityNotFoundException
import android.content.Intent
import android.text.format.Formatter
import androidx.activity.compose.LocalActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.isImeVisible
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.relocation.BringIntoViewRequester
import androidx.compose.foundation.relocation.bringIntoViewRequester
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.Checkbox
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.NavigationRail
import androidx.compose.material3.NavigationRailItem
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.core.content.FileProvider
import androidx.lifecycle.compose.LifecycleStartEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import com.memolight.android.R
import com.memolight.android.backup.BackupUiState
import com.memolight.android.backup.BackupViewModel
import com.memolight.android.backup.ConnectionPhase
import com.memolight.android.backup.IncomingOffer
import com.memolight.android.backup.LibraryPhoto
import com.memolight.android.backup.MAX_PAIRED_DEVICES
import com.memolight.android.backup.OutgoingPhase
import com.memolight.android.backup.PairedDevice
import com.memolight.protocol.BatchProgress
import com.memolight.protocol.BatchOutcome
import com.memolight.protocol.PhotoFailure
import com.memolight.protocol.PhotoStage
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

private val destinations = listOf(
    "备份" to R.drawable.backup,
    "备份库" to R.drawable.photos,
    "使用指南" to R.drawable.guide,
    "设置" to R.drawable.settings,
)
private val deviceActionPadding = PaddingValues(horizontal = 0.dp, vertical = 8.dp)

@Composable
internal fun MemolightApp(model: BackupViewModel = viewModel()) {
    val state by model.state.collectAsStateWithLifecycle()
    val context = LocalContext.current
    val activity = LocalActivity.current
    val focus = LocalFocusManager.current
    val keyboard = LocalSoftwareKeyboardController.current
    var tab by rememberSaveable { mutableIntStateOf(0) }
    val backupScroll = rememberScrollState()
    val scope = rememberCoroutineScope()

    val pick = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(150)) { model.select(it) }
    val export = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/octet-stream"), model::finishExport)

    val incoming = state.incoming
    val viewIncoming: (() -> Unit)? = incoming?.let { offer ->
        {
            if (model.viewIncoming(offer)) {
                focus.clearFocus()
                keyboard?.hide()
                tab = 0
                scope.launch { backupScroll.scrollTo(0) }
            }
        }
    }
    val expired = state.expiredSender
    var foreground by remember { mutableIntStateOf(0) }
    // Recheck provider access on foreground and when a previously unread selection needs confirmation.
    val previews = remember(foreground, state.review) { PreviewCache<PreviewKey, SelectionPreview>(scope, 24) }
    LaunchedEffect(tab) { if (tab == 1) model.watchLibrary() }
    LifecycleStartEffect(model, activity) {
        foreground++
        onStopOrDispose { if (activity?.isChangingConfigurations != true) model.stopHosting() }
    }

    val selectTab = { index: Int -> tab = index }
    val openLibrary = { selectTab(1) }
    val scheme = if (isSystemInDarkTheme()) darkColorScheme(primary = Color(0xffc4bbff))
    else lightColorScheme(primary = Color(0xff5749c5))
    MaterialTheme(colorScheme = scheme) {
        WorkspaceScaffold(
            tab,
            selectTab,
            reminder = {
                if (incoming != null && viewIncoming != null &&
                    (state.viewedOffer !== incoming || tab != 0 || backupScroll.canScrollBackward)
                ) {
                    Column(Modifier.padding(horizontal = 20.dp)) {
                        val source = state.sender?.let { "设备 ${state.shortId(it)} · ${it.channel.title}" }.orEmpty()
                        IncomingTime(incoming, "$source 请求发送 ${incoming.count} 张照片")
                        TextButton(onClick = viewIncoming, contentPadding = deviceActionPadding) { Text("查看接收请求") }
                    }
                } else if (incoming == null && expired != null) {
                    Column(Modifier.padding(horizontal = 20.dp)) {
                        Text(
                            "设备 ${state.shortId(expired)} 的接收请求已超时。连接已结束，请重新配对。",
                            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                            style = MaterialTheme.typography.bodyMedium,
                        )
                        TextButton(onClick = {
                            focus.clearFocus()
                            keyboard?.hide()
                            tab = 0
                            model.showExpiredDevice(expired.id)
                        }, contentPadding = deviceActionPadding) { Text("查看设备") }
                    }
                }
            },
        ) {
            when (tab) {
                0 -> CompositionLocalProvider(LocalPreviews provides previews) {
                    BackupPage(state, model, backupScroll, openLibrary, viewIncoming) {
                        try {
                            pick.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly))
                        } catch (_: ActivityNotFoundException) {
                            model.pickerUnavailable()
                        } catch (_: SecurityException) {
                            model.pickerUnavailable()
                        }
                    }
                }
                1 -> LibraryPage(
                    state.photos,
                    state.loadingLibrary,
                    state.libraryLoadFailed,
                    state.libraryUnreadable,
                    state.libraryFeedback,
                    model::clearLibraryFeedback,
                    retry = model::retryLibrary,
                    preview = { photo ->
                        try {
                            val uri = FileProvider.getUriForFile(context, "${context.packageName}.photos", photo.file)
                            context.startActivity(Intent(Intent.ACTION_VIEW).apply {
                                setDataAndType(uri, photo.mimeType)
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            })
                        } catch (_: ActivityNotFoundException) {
                            model.previewUnavailable(photo)
                        } catch (_: IllegalArgumentException) {
                            model.previewUnavailable(photo)
                        } catch (_: SecurityException) {
                            model.previewUnavailable(photo)
                        }
                    },
                    share = { photo ->
                        try {
                            val uri = FileProvider.getUriForFile(context, "${context.packageName}.photos", photo.file)
                            val share = Intent(Intent.ACTION_SEND).apply {
                                type = photo.mimeType
                                putExtra(Intent.EXTRA_STREAM, uri)
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            }
                            context.startActivity(Intent.createChooser(share, null))
                        } catch (_: ActivityNotFoundException) {
                            model.shareUnavailable(photo)
                        } catch (_: IllegalArgumentException) {
                            model.shareUnavailable(photo)
                        } catch (_: SecurityException) {
                            model.shareUnavailable(photo)
                        }
                    },
                    export = { photo ->
                        model.prepareExport(photo)
                        try {
                            export.launch(photo.name)
                        } catch (_: ActivityNotFoundException) {
                            model.exportUnavailable(photo)
                        } catch (_: SecurityException) {
                            model.exportUnavailable(photo)
                        }
                    },
                )
                2 -> GuidePage()
                else -> SettingsPage(model)
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun WorkspaceScaffold(
    tab: Int,
    selectTab: (Int) -> Unit,
    reminder: @Composable () -> Unit,
    content: @Composable () -> Unit,
) {
    val pages = rememberSaveableStateHolder()
    BoxWithConstraints(Modifier.fillMaxSize()) {
        val sideNavigation = usesSideNavigation(maxWidth)
        Scaffold(bottomBar = {
            if (!sideNavigation) {
                NavigationBar {
                    destinations.forEachIndexed { index, (label, icon) ->
                        NavigationBarItem(
                            selected = tab == index,
                            onClick = { selectTab(index) },
                            icon = { Icon(painterResource(icon), contentDescription = null) },
                            label = { Text(label) },
                        )
                    }
                }
            }
        }) { insets ->
            Row(Modifier.fillMaxSize().padding(insets).consumeWindowInsets(insets)) {
                if (sideNavigation) {
                    NavigationRail {
                        destinations.forEachIndexed { index, (label, icon) ->
                            NavigationRailItem(
                                selected = tab == index,
                                onClick = { selectTab(index) },
                                icon = { Icon(painterResource(icon), contentDescription = null) },
                                label = { Text(label) },
                            )
                        }
                    }
                }
                Column(Modifier.weight(1f)) {
                    reminder()
                    if (tab != 2 && ((tab != 0 && tab != 3) || !WindowInsets.isImeVisible)) {
                        Text(
                            destinations[tab].first,
                            style = MaterialTheme.typography.headlineMedium,
                            modifier = Modifier.padding(horizontal = 20.dp, vertical = 16.dp).semantics { heading() },
                        )
                    }
                    pages.SaveableStateProvider(tab, content)
                }
            }
        }
    }
}

private val LibraryPhoto.mimeType: String
    get() = when (file.extension) {
        "jpg" -> "image/jpeg"
        "heic" -> "image/heic"
        else -> "image/png"
    }

@Composable
private fun IncomingTime(offer: IncomingOffer, summary: String? = null) {
    var seconds by remember(offer) { mutableLongStateOf(offer.remainingSeconds()) }
    LaunchedEffect(offer) {
        while (seconds > 0) {
            delay(250)
            seconds = offer.remainingSeconds()
        }
    }
    Text(
        listOfNotNull(summary, "剩余 $seconds 秒").joinToString(" · "),
        style = MaterialTheme.typography.bodyMedium,
    )
    if (seconds in 1..15) Text(
        "即将超时，未确认将断开连接。",
        color = MaterialTheme.colorScheme.error,
        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
    )
}

@Composable
private fun BackupPage(
    state: BackupUiState,
    model: BackupViewModel,
    scroll: ScrollState,
    openLibrary: () -> Unit,
    viewIncoming: (() -> Unit)?,
    choosePhotos: () -> Unit,
) {
    state.review?.let { review ->
        ConfirmSelection(review, state::shortId, model::dismissReview, { model.confirmReview(review) }, viewIncoming)
    }
    Column(
        Modifier.fillMaxSize().imePadding().verticalScroll(scroll).padding(horizontal = 20.dp, vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        state.incoming?.takeIf { state.viewedOffer === it }?.let { offer ->
            Card(Modifier.fillMaxWidth()) {
                Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("确认接收 ${offer.count} 张照片", style = MaterialTheme.typography.titleMedium)
                    Text("来自设备 ${state.sender?.let(state::shortId)} · ${state.sender?.channel?.title}。确认后保存到本机光影拾记备份库。")
                    IncomingTime(offer)
                    Text("超时后连接将结束，需重新配对。", style = MaterialTheme.typography.bodySmall)
                    BatchActions("确认接收", { model.decide(offer, true) }, "拒绝本批", { model.decide(offer, false) })
                }
            }
        }
        if (state.devices.isNotEmpty()) {
            DevicesPanel(state, model, openLibrary, viewIncoming)
            if (state.connectedCount > 0) {
                BatchPanel(state, model, choosePhotos, viewIncoming)
            }
        }
        if (state.connection != ConnectionPhase.READY) {
            state.restoring?.let { device ->
                Text("重新配对设备 ${state.shortId(device)} · ${device.channel.title}", style = MaterialTheme.typography.titleMedium)
                Text("本次配对将沿用这台设备的记录。请核对新标识，配对后不会自动发送照片。")
            }
            if (state.connection == ConnectionPhase.DISCONNECTED &&
                (state.devices.any { it.connected } || state.replacingDevice != null)
            ) {
                TextButton(onClick = { model.cancelPairing() }) {
                    Text(when {
                        state.connectedCount == 0 -> "连接其他设备"
                        state.replacingDevice != null -> "取消配对"
                        else -> "取消添加设备"
                    })
                }
            }
            PairingPanel(state, model)
        }
        if (state.connection == ConnectionPhase.READY || state.connection == ConnectionPhase.DISCOVERING) {
            state.message?.let { Text(it, color = MaterialTheme.colorScheme.onSurfaceVariant) }
        }
        if (state.connection == ConnectionPhase.DISCONNECTED) HotspotPanel(model)
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun DevicesPanel(
    state: BackupUiState,
    model: BackupViewModel,
    openLibrary: () -> Unit,
    viewIncoming: (() -> Unit)?,
) {
    val connected = state.connectedCount
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                Text(if (connected > 0) "已配对设备" else "本次设备", style = MaterialTheme.typography.titleLarge,
                    modifier = Modifier.align(Alignment.CenterVertically))
                if (state.connection == ConnectionPhase.READY) {
                    TextButton(
                        enabled = state.canAddDevice,
                        onClick = { model.addDevice() },
                        contentPadding = deviceActionPadding,
                    ) { Text("添加设备") }
                }
            }
            if (state.connection == ConnectionPhase.READY && connected == MAX_PAIRED_DEVICES) {
                Text("已连接 $MAX_PAIRED_DEVICES 台设备。断开一台后可以继续添加。")
            }
            state.devices.forEach { device ->
                key(device.id) {
                    HorizontalDivider()
                    DeviceRow(device, state, model, openLibrary, viewIncoming)
                }
            }
        }
    }
}

@Composable
private fun BatchPanel(
    state: BackupUiState,
    model: BackupViewModel,
    choosePhotos: () -> Unit,
    viewIncoming: (() -> Unit)?,
) {
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Text("本批照片", style = MaterialTheme.typography.titleLarge)
            Text("支持 JPEG、HEIC、PNG 静态原件。请先将云端原件下载到本机。", style = MaterialTheme.typography.bodySmall)
            state.selectionNotice?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            if (state.devices.any { it.outgoing?.running == true }) {
                Text("更改选片或勾选只影响下次发送。", style = MaterialTheme.typography.bodySmall)
            }
            val selection = state.selection
            if (selection == null) {
                state.blockedReason?.let { Text(it, style = MaterialTheme.typography.bodyMedium) }
                Button(onClick = choosePhotos, enabled = state.canChoosePhotos) { Text("选择照片") }
            } else {
                SelectionReview(selection, "已选 ${selection.count} 张照片", viewIncoming)
                Text("已选 ${selection.count} 张 · 发给 ${state.targets.size} 台设备")
                if (state.targets.isNotEmpty()) {
                    Text(state.targets.joinToString("、", transform = state::shortId))
                }
                state.blockedReason?.let { Text(it, style = MaterialTheme.typography.bodyMedium) }
                BatchActions("发送照片", { model.send(state) }, "重新选择", choosePhotos, state.canStart, state.canChoosePhotos)
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class, androidx.compose.foundation.ExperimentalFoundationApi::class)
@Composable
private fun DeviceRow(
    device: PairedDevice,
    state: BackupUiState,
    model: BackupViewModel,
    openLibrary: () -> Unit,
    viewIncoming: (() -> Unit)?,
) {
    val deviceAnchor = remember { BringIntoViewRequester() }
    if (state.revealDeviceId == device.id) {
        LaunchedEffect(device.id) {
            deviceAnchor.bringIntoView()
            model.didRevealDevice(device.id)
        }
    }
    val active = device.receiving || device.outgoing == OutgoingPhase.SENDING
    val reviewing = state.incoming?.peerId == device.id
    var managing by remember(device.id, state.incoming) { mutableStateOf(false) }
    val waiting = device.outgoing?.running == true
    val label = "设备 ${state.shortId(device)} · ${device.channel.title}"
    FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Row(
            modifier = Modifier.align(Alignment.CenterVertically).heightIn(min = 48.dp).toggleable(
                value = device.selected,
                enabled = device.connected && state.canChooseTargets,
                role = Role.Checkbox,
                onValueChange = { model.toggleRecipient(device.id) },
            ),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Checkbox(checked = device.selected, onCheckedChange = null, enabled = device.connected && state.canChooseTargets)
            Text(label, modifier = Modifier.padding(start = 8.dp))
        }
        val action = when {
            !device.connected -> "重新配对"
            reviewing -> if (managing) "收起操作" else "管理连接"
            active -> "中止并断开"
            waiting -> "取消等待并断开"
            else -> "断开连接"
        }
        TextButton(
            enabled = device.connected || state.canAddDevice,
            onClick = {
                when {
                    reviewing -> managing = !managing
                    device.connected -> model.disconnectPeer(device.id)
                    else -> model.addDevice(replacing = device.id)
                }
            },
            contentPadding = deviceActionPadding,
            modifier = Modifier.semantics { contentDescription = "$action，$label" },
        ) { Text(action) }
    }
    if (!device.connected) {
        Text(
            if (device.reviewExpired) "未及时确认接收，连接已结束。请重新配对。" else "连接已断开",
            modifier = Modifier.bringIntoViewRequester(deviceAnchor),
        )
    } else if (reviewing) {
        Text("待确认接收", color = MaterialTheme.colorScheme.primary)
        if (managing) {
            Text("拒绝本批会保留连接。断开后需重新配对。", style = MaterialTheme.typography.bodySmall)
            TextButton(onClick = {
                if (model.state.value.incoming === state.incoming) model.disconnectPeer(device.id)
            }) { Text("取消等待并断开") }
        }
    } else if (active || waiting) {
        Text("断开后保留已保存的照片，继续时需重新配对。", style = MaterialTheme.typography.bodySmall)
    }
    if (device.incomingRejected && !reviewing) Text(if (device.connected) "本批已拒绝 · 连接保留" else "本批已拒绝")
    device.incomingProgress?.let { progress ->
        if (device.incomingRejected || reviewing || device.reviewExpired) Text("上次接收", style = MaterialTheme.typography.titleMedium)
        else if (device.outgoing != null) Text("接收", style = MaterialTheme.typography.titleMedium)
        if (device.incomingInterrupted) {
            Text(if (device.connected) "上次接收已中断，请让对方重试。" else "接收已中断，请重新配对。", style = MaterialTheme.typography.titleMedium)
            Counters(progress)
        } else if (device.incomingRejected || reviewing || device.reviewExpired) {
            Counters(progress)
        } else {
            ProgressPanel(progress, receiving = true, running = device.receiving)
        }
        if (!device.receiving && progress.stored + progress.skipped > 0) {
            Text("已备份的照片保存在光影拾记备份库。")
            TextButton(onClick = openLibrary) { Text("打开备份库") }
        }
    }
    val progress = device.outgoingProgress
    device.sentPhotos?.let { photos ->
        val heading = if (device.outgoing?.running == true) "发送" else "上次发送"
        val title = "$heading ${photos.count} 张 · 设备 ${state.shortId(device)}"
        Text(title, style = MaterialTheme.typography.titleMedium)
        if (device.outgoing?.running != true) {
            SelectionReview(photos, title, viewIncoming, progress?.failedIndices.orEmpty())
        }
    }
    when (device.outgoing) {
        OutgoingPhase.SENDING, OutgoingPhase.COMPLETED -> if (progress != null) {
            ProgressPanel(progress, receiving = false, running = device.outgoing == OutgoingPhase.SENDING)
        }
        null -> Unit
        else -> {
            Text(when (device.outgoing) {
                OutgoingPhase.QUEUED -> "等待发送"
                OutgoingPhase.WAITING -> "等待接收端确认"
                OutgoingPhase.DECLINED -> "接收端拒绝了本批"
                OutgoingPhase.BUSY -> "对方设备忙，请稍后重试"
                OutgoingPhase.INTERRUPTED -> {
                    val reason = if (progress != null && progress.completed == progress.total) "未收到本批最终确认" else "发送已中断"
                    if (device.connected) "$reason，可重试这一批。" else "$reason，请重新配对。"
                }
                else -> error("Transfer state already handled")
            })
            progress?.let { Counters(it) }
            if (device.outgoing == OutgoingPhase.WAITING) LinearProgressIndicator(Modifier.fillMaxWidth())
        }
    }
    if (device.connected && (device.needsRetry || device.outgoing == OutgoingPhase.COMPLETED)) {
        val action = if (device.needsRetry) "重试这一批" else "重发同一批"
        if (device.needsRetry && !device.selected) Text("只重试设备 ${state.shortId(device)} 的原选片，不影响当前勾选。")
        if (!device.needsRetry && !device.selected) Text("请勾选设备 ${state.shortId(device)} 后重发。")
        if (reviewing || device.receiving) Text("处理完这台设备的来件后可继续。")
        TextButton(
            enabled = state.canRetry(device.id),
            onClick = { model.retry(device) },
            modifier = Modifier.semantics { contentDescription = "$action，仅发送给$label" },
        ) { Text(action) }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun BatchActions(
    primary: String,
    action: () -> Unit,
    secondary: String,
    alternative: () -> Unit,
    primaryEnabled: Boolean = true,
    secondaryEnabled: Boolean = true,
) {
    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Button(onClick = action, enabled = primaryEnabled) { Text(primary) }
        TextButton(onClick = alternative, enabled = secondaryEnabled) { Text(secondary) }
    }
}

internal val BatchProgress.resultTitle: String get() = when (classification) {
    BatchOutcome.INCOMPLETE -> "备份中断 · 还有 ${total - completed} 张未确认"
    BatchOutcome.FAILED -> "本批照片备份失败"
    BatchOutcome.PARTIAL -> "部分照片备份失败"
    BatchOutcome.DUPLICATE -> "$total 张均已备份"
    BatchOutcome.COMPLETED -> "备份完成"
}

@Composable
private fun ProgressPanel(progress: BatchProgress, receiving: Boolean, running: Boolean) {
    val context = LocalContext.current
    val title = when {
        running && receiving -> "正在接收照片"
        running -> "正在发送照片"
        else -> progress.resultTitle
    }
    Text(title, style = MaterialTheme.typography.titleMedium)
    if (running) {
        Text(when (progress.stage) {
            PhotoStage.PREPARING -> "正在准备原件"
            PhotoStage.CHECKING -> "正在检查已有备份"
            PhotoStage.TRANSFERRING -> if (receiving) "正在接收原件" else "正在发送原件"
            PhotoStage.FINALIZING -> if (receiving) "正在校验并保存" else "等待接收端保存"
            null -> if (receiving && progress.completed < progress.total) "等待发送端传送原件" else "等待批次完成"
        })
        if (progress.byteCount > 0) {
            Text("${Formatter.formatFileSize(context, progress.bytes)} / ${Formatter.formatFileSize(context, progress.byteCount)}")
            LinearProgressIndicator(
                progress = { (progress.bytes.toDouble() / progress.byteCount).toFloat().coerceIn(0f, 1f) },
                modifier = Modifier.fillMaxWidth(),
            )
        }
    }
    Counters(progress)
    if (!running) {
        if (progress.failedIndices.isNotEmpty()) {
            Text("未能备份选片中的第 ${progress.failedIndices.take(8).joinToString("、") { (it + 1).toString() }} 张" +
                if (progress.failedIndices.size > 8) "等，点「查看已选」核对。" else "。")
        }
        progress.failures.sortedBy { it.ordinal }.forEach { failure ->
            Text(
                when (failure) {
                    PhotoFailure.INTEGRITY -> "照片校验失败，请重试。"
                    PhotoFailure.UNSUPPORTED -> "此原件格式暂不支持。请选择 JPEG、HEIC 或 PNG 照片。"
                    PhotoFailure.CORRUPT -> "备份库中的同内容副本校验失败。"
                    PhotoFailure.CHANGED -> "原件已变化，请重新选择照片。"
                    PhotoFailure.STAGING -> "本机无法暂存原件，请检查本机可用空间后重试。"
                    PhotoFailure.SOURCE -> if (receiving) "发送端无法读取原件。请在发送设备检查照片权限或下载原件。"
                        else "无法读取照片原件。请下载原件或重新选择照片。"
                    PhotoFailure.STORAGE -> "无法保存照片，请检查接收端的存储空间和权限。"
                    PhotoFailure.LIBRARY -> "备份库版本不兼容，请更新接收端应用。"
                    PhotoFailure.REJECTED -> "接收端未能备份此照片。"
                },
                color = MaterialTheme.colorScheme.error,
            )
        }
    }
    if (running) {
        LinearProgressIndicator(
            progress = { (progress.completed.toFloat() / progress.total).coerceIn(0f, 1f) },
            modifier = Modifier.fillMaxWidth(),
        )
    }
}

@Composable
private fun Counters(progress: BatchProgress) {
    Text("已处理 ${progress.completed} / ${progress.total}")
    Text("新增 ${progress.stored} · 已备份 ${progress.skipped} · 失败 ${progress.failed} · 未完成 ${progress.total - progress.completed}")
}
