package com.memolight.android.ui

import android.content.ActivityNotFoundException
import android.content.Intent
import android.text.format.Formatter
import androidx.activity.compose.LocalActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Icon
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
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
import com.memolight.protocol.BatchProgress
import com.memolight.protocol.PhotoFailure
import com.memolight.protocol.PhotoStage

@Composable
internal fun MemolightApp(model: BackupViewModel = viewModel()) {
    val state by model.state.collectAsStateWithLifecycle()
    val context = LocalContext.current
    val activity = LocalActivity.current
    var tab by rememberSaveable { mutableIntStateOf(0) }
    var exportPhoto by remember { mutableStateOf<LibraryPhoto?>(null) }

    val pick = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(150)) { model.select(it) }
    val export = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/octet-stream")) { target ->
        val photo = exportPhoto
        exportPhoto = null
        if (photo != null && target != null) model.export(photo, target)
    }

    val incoming = state.incomingCount
    LaunchedEffect(incoming) { if (incoming != null) tab = 0 }
    LaunchedEffect(tab) { if (tab == 1) model.watchLibrary() }
    LifecycleStartEffect(model, activity) {
        onStopOrDispose { if (activity?.isChangingConfigurations != true) model.stopHosting() }
    }

    val openLibrary = { tab = 1 }
    val scheme = if (isSystemInDarkTheme()) darkColorScheme(primary = Color(0xffc4bbff))
    else lightColorScheme(primary = Color(0xff5749c5))
    MaterialTheme(colorScheme = scheme) {
        Scaffold(bottomBar = {
            NavigationBar {
                val destinations = listOf("备份" to R.drawable.backup, "备份库" to R.drawable.photos, "使用指南" to R.drawable.guide)
                destinations.forEachIndexed { index, (label, icon) ->
                    NavigationBarItem(
                        selected = tab == index,
                        onClick = { tab = index },
                        icon = { Icon(painterResource(icon), contentDescription = null) },
                        label = { Text(label) },
                    )
                }
            }
        }) { insets ->
            Column(Modifier.fillMaxSize().padding(insets)) {
                Text(
                    "光影拾记", style = MaterialTheme.typography.headlineMedium,
                    modifier = Modifier.padding(horizontal = 20.dp, vertical = 16.dp),
                )
                when (tab) {
                    0 -> BackupPage(state, model, openLibrary) {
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
                            exportPhoto = photo
                            export.launch(photo.name)
                        },
                    )
                    else -> GuidePage()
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
private fun BackupPage(state: BackupUiState, model: BackupViewModel, openLibrary: () -> Unit, choosePhotos: () -> Unit) {
    Column(
        Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(horizontal = 20.dp, vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        if (state.connection == ConnectionPhase.READY) {
            Card(Modifier.fillMaxWidth()) {
                Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    Text("设备已配对 · ${state.channel?.title.orEmpty()}", style = MaterialTheme.typography.titleMedium)
                    TransferActions(state, model, openLibrary, choosePhotos)
                    HorizontalDivider()
                    TextButton(onClick = { model.disconnect() }) { Text("断开连接") }
                }
            }
        } else {
            PairingPanel(state, model)
            if (state.connection == ConnectionPhase.DISCONNECTED || state.connection == ConnectionPhase.DISCOVERING) {
                NearbyPanel(state, model)
            }
        }
        state.message?.let { Text(it, color = MaterialTheme.colorScheme.onSurfaceVariant) }
        if (state.connection == ConnectionPhase.DISCONNECTED) HotspotPanel(model)
        state.interruptedProgress?.let {
            Text("本批已中断", style = MaterialTheme.typography.titleMedium)
            Counters(it)
        }
    }
}

@Composable
private fun TransferActions(state: BackupUiState, model: BackupViewModel, openLibrary: () -> Unit, choosePhotos: () -> Unit) {
    val offer = state.incomingCount
    if (offer != null) {
        Text("确认接收 $offer 张照片", style = MaterialTheme.typography.titleMedium)
        Text("这批照片来自对方设备，接收后将保存到本机备份库。")
        BatchActions("确认接收", { model.decide(true) }, "拒绝本批", { model.decide(false) })
        return
    }
    state.incomingProgress?.let {
        ProgressPanel(it, receiving = true, running = state.receiving)
        if (!state.receiving) {
            TextButton(onClick = openLibrary) { Text("打开备份库") }
            HorizontalDivider()
        }
    }
    if (state.receiving) return
    val outgoing = state.outgoingProgress
    if (outgoing != null) {
        ProgressPanel(outgoing, receiving = false, running = state.sending)
    } else if (state.sending) {
        Text("等待接收端确认")
        Text("已提交 ${state.selectionCount} 张照片，请在对方设备上确认接收。")
        LinearProgressIndicator(Modifier.fillMaxWidth())
    }
    if (state.canStart && outgoing != null) {
        if (outgoing.failed == 0) {
            BatchActions("继续选择照片", choosePhotos, "重发同一批", model::send)
        } else {
            BatchActions("重发同一批", model::send, "继续选择照片", choosePhotos)
        }
    } else if (state.canStart) {
        Text(if (state.selectionCount == 0) "选择要备份的照片" else "已选 ${state.selectionCount} 张照片")
        if (state.selectionCount > 0) {
            Text("发送后，请在对方设备上确认接收。")
            BatchActions(if (state.retrying) "重试这一批" else "发送照片", model::send, "重新选择", choosePhotos)
        } else {
            Text("两端都可以选择照片并发送给对方。")
            Button(onClick = choosePhotos) { Text("选择照片") }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun BatchActions(primary: String, action: () -> Unit, secondary: String, alternative: () -> Unit) {
    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Button(onClick = action) { Text(primary) }
        TextButton(onClick = alternative) { Text(secondary) }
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
