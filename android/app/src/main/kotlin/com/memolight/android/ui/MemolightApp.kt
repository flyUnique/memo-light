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
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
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
import androidx.compose.ui.semantics.Role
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
import com.memolight.android.backup.LibraryPhoto
import com.memolight.android.backup.MAX_PAIRED_DEVICES
import com.memolight.android.backup.OutgoingPhase
import com.memolight.android.backup.PairedDevice
import com.memolight.protocol.BatchProgress
import com.memolight.protocol.PhotoFailure
import com.memolight.protocol.PhotoStage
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
    LaunchedEffect(tab) { if (tab == 1) model.watchLibrary() }
    LifecycleStartEffect(model, activity) {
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
            viewIncoming = if (incoming != null && (tab != 0 || backupScroll.canScrollBackward)) {
                {
                    focus.clearFocus()
                    keyboard?.hide()
                    tab = 0
                    scope.launch { backupScroll.scrollTo(0) }
                }
            } else null,
        ) {
            when (tab) {
                0 -> BackupPage(state, model, backupScroll, openLibrary) {
                    pick.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly))
                }
                1 -> LibraryPage(
                    state.photos,
                    state.loadingLibrary,
                    state.libraryLoadFailed,
                    state.libraryMessage,
                    retry = model::retryLibrary,
                    preview = { photo ->
                        try {
                            val uri = FileProvider.getUriForFile(context, "${context.packageName}.photos", photo.file)
                            context.startActivity(Intent(Intent.ACTION_VIEW).apply {
                                setDataAndType(uri, photo.mimeType)
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            })
                        } catch (_: ActivityNotFoundException) {
                            model.previewUnavailable()
                        } catch (_: IllegalArgumentException) {
                            model.previewUnavailable()
                        } catch (_: SecurityException) {
                            model.previewUnavailable()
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
                            model.shareUnavailable()
                        } catch (_: IllegalArgumentException) {
                            model.shareUnavailable()
                        } catch (_: SecurityException) {
                            model.shareUnavailable()
                        }
                    },
                    export = { photo ->
                        model.prepareExport(photo)
                        export.launch(photo.name)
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
    viewIncoming: (() -> Unit)?,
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
                    if (viewIncoming != null) {
                        TextButton(
                            onClick = viewIncoming,
                            modifier = Modifier.padding(horizontal = 20.dp),
                            contentPadding = deviceActionPadding,
                        ) { Text("查看接收请求") }
                    }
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
private fun BackupPage(
    state: BackupUiState,
    model: BackupViewModel,
    scroll: ScrollState,
    openLibrary: () -> Unit,
    choosePhotos: () -> Unit,
) {
    Column(
        Modifier.fillMaxSize().imePadding().verticalScroll(scroll).padding(horizontal = 20.dp, vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        state.incoming?.let { offer ->
            Card(Modifier.fillMaxWidth()) {
                Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("确认接收 ${offer.count} 张照片", style = MaterialTheme.typography.titleMedium)
                    Text("设备 ${offer.peerId} 发送了这批照片。接收后将保存到本机备份库。")
                    BatchActions("确认接收", { model.decide(offer, true) }, "拒绝本批", { model.decide(offer, false) })
                }
            }
        }
        if (state.devices.isNotEmpty()) {
            DevicesPanel(state, model, openLibrary)
            if (state.connectedCount > 0) {
                BatchPanel(state, model, choosePhotos)
            }
        }
        if (state.connection != ConnectionPhase.READY) {
            state.replacingDevice?.let { Text("重新配对设备 $it", style = MaterialTheme.typography.titleMedium) }
            if (state.connection == ConnectionPhase.DISCONNECTED &&
                (state.devices.any { it.connected } || state.replacingDevice != null)
            ) {
                TextButton(onClick = { model.cancelPairing() }) { Text("取消添加设备") }
            }
            PairingPanel(state, model)
            if (state.connection == ConnectionPhase.DISCONNECTED || state.connection == ConnectionPhase.DISCOVERING) {
                NearbyPanel(state, model)
            }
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
                    DeviceRow(device, state, connected == 1, model, openLibrary)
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
) {
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Text("本批照片", style = MaterialTheme.typography.titleLarge)
            if (state.selectionCount == 0) {
                Button(onClick = choosePhotos) { Text("选择照片") }
            } else {
                Text("已选 ${state.selectionCount} 张照片")
                BatchActions("发送照片", model::send, "重新选择", choosePhotos, state.canStart, !state.sending)
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun DeviceRow(
    device: PairedDevice,
    state: BackupUiState,
    onlyRecipient: Boolean,
    model: BackupViewModel,
    openLibrary: () -> Unit,
) {
    FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
        Row(
            modifier = Modifier.align(Alignment.CenterVertically).heightIn(min = 48.dp).toggleable(
                value = device.selected,
                enabled = device.connected && !state.sending,
                role = Role.Checkbox,
                onValueChange = { model.toggleRecipient(device.id) },
            ),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Checkbox(checked = device.selected, onCheckedChange = null, enabled = device.connected && !state.sending)
            Text("设备 ${device.id} · ${device.channel.title}", modifier = Modifier.padding(start = 8.dp))
        }
        if (device.connected) {
            TextButton(onClick = { model.disconnectPeer(device.id) }, contentPadding = deviceActionPadding) {
                Text("断开连接")
            }
        } else {
            TextButton(
                enabled = state.canAddDevice,
                onClick = { model.addDevice(replacing = device.id) },
                contentPadding = deviceActionPadding,
            ) { Text("重新配对") }
        }
    }
    if (!device.connected) Text("连接已断开")
    if (device.incomingRejected) Text("已拒绝本批照片。")
    device.incomingProgress?.let { progress ->
        if (device.outgoing != null) Text("接收")
        if (device.incomingInterrupted) {
            Text("接收已中断", style = MaterialTheme.typography.titleMedium)
            Counters(progress)
        } else {
            ProgressPanel(progress, receiving = true, running = device.receiving)
        }
        if (!device.receiving && progress.stored + progress.skipped > 0) {
            TextButton(onClick = openLibrary) { Text("打开备份库") }
        }
    }
    val progress = device.outgoingProgress
    if (device.incomingProgress != null && device.outgoing != null) Text("发送")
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
                OutgoingPhase.INTERRUPTED -> "发送已中断"
                else -> error("Transfer state already handled")
            })
            progress?.let { Counters(it) }
            if (device.outgoing == OutgoingPhase.WAITING) LinearProgressIndicator(Modifier.fillMaxWidth())
        }
    }
    val needsRetry = when (device.outgoing) {
        OutgoingPhase.DECLINED, OutgoingPhase.BUSY, OutgoingPhase.INTERRUPTED -> true
        OutgoingPhase.COMPLETED -> (progress?.failed ?: 0) > 0
        else -> false
    }
    if (device.connected && (needsRetry || (onlyRecipient && device.outgoing == OutgoingPhase.COMPLETED))) {
        TextButton(enabled = state.canRetry(device.id), onClick = { model.retry(device.id) }) {
            Text(if (needsRetry) "重试这一批" else "重发同一批")
        }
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

@Composable
private fun ProgressPanel(progress: BatchProgress, receiving: Boolean, running: Boolean) {
    val context = LocalContext.current
    val title = when {
        running && receiving -> "正在接收照片"
        running -> "正在发送照片"
        progress.failed > 0 && progress.failed == progress.total -> "本批照片备份失败"
        progress.failed > 0 -> "部分照片备份失败"
        else -> "备份完成"
    }
    Text(title, style = MaterialTheme.typography.titleMedium)
    if (!running && progress.skipped == progress.total) Text("接收端已有这批照片的完整副本。")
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
        progress.failures.sortedBy { it.ordinal }.forEach { failure ->
            Text(
                when (failure) {
                    PhotoFailure.INTEGRITY -> "照片校验失败，请重试。"
                    PhotoFailure.UNSUPPORTED -> "此原件格式暂不支持。请选择 JPEG、HEIC 或 PNG 照片。"
                    PhotoFailure.CORRUPT -> "备份库中的同内容副本校验失败。"
                    PhotoFailure.SOURCE -> "无法读取照片原件。请确认原件已下载到设备。"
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
