package com.memolight.android.ui

import android.content.ContentResolver
import android.graphics.Bitmap
import android.net.Uri
import android.os.CancellationSignal
import android.provider.OpenableColumns
import android.util.Size
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.memolight.android.backup.PairedDevice
import com.memolight.android.backup.SelectedPhotos
import com.memolight.android.backup.SendRequest
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import java.io.IOException
import kotlin.coroutines.resume

/** Only the first thumbnail and the visible rows of an open review need picker access. */
@Composable
internal fun SelectionReview(
    selection: SelectedPhotos,
    title: String,
    viewIncoming: (() -> Unit)?,
    failedIndices: List<Int> = emptyList(),
) {
    var reviewing by remember(selection) { mutableStateOf(false) }
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        SelectionItem(selection, 0, false, compact = true)
        TextButton(
            onClick = { reviewing = true },
            modifier = Modifier.semantics { contentDescription = "查看已选，$title" },
        ) { Text("查看已选") }
    }
    if (reviewing) {
        AlertDialog(
            onDismissRequest = { reviewing = false },
            title = { Text(title) },
            text = {
                Column {
                    if (viewIncoming != null) {
                        TextButton(onClick = {
                            reviewing = false
                            viewIncoming()
                        }) { Text("查看接收请求") }
                    }
                    LazyColumn(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        items(selection.count) { index ->
                            SelectionItem(selection, index, index in failedIndices, compact = false)
                        }
                    }
                }
            },
            confirmButton = { TextButton(onClick = { reviewing = false }) { Text("关闭") } },
        )
    }
}

@Composable
internal fun ConfirmSelection(
    request: SendRequest,
    shortId: (PairedDevice) -> String,
    dismiss: () -> Unit,
    confirm: () -> Unit,
    viewIncoming: (() -> Unit)?,
) {
    val photos = request.selection
    AlertDialog(
        onDismissRequest = dismiss,
        title = { Text("核对上次选片") },
        text = {
            LazyColumn(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                item { Text("上次有照片未能读取。请确认选片未变，或重新选择照片。") }
                item { Text("已选 ${photos.count} 张 · " + request.targets.joinToString("、") { "设备 ${shortId(it)} · ${it.channel.title}" }) }
                if (viewIncoming != null) item {
                    TextButton(onClick = { dismiss(); viewIncoming() }) { Text("查看接收请求") }
                }
                items(photos.count) { index ->
                    SelectionItem(photos, index, false, compact = false)
                }
            }
        },
        confirmButton = { TextButton(onClick = confirm) { Text("确认发送") } },
        dismissButton = { TextButton(onClick = dismiss) { Text("取消") } },
    )
}

internal class SelectionPreview(val name: String?, val bitmap: Bitmap?)
internal data class PreviewKey(val selectionId: Any, val index: Int)
internal val LocalPreviews = staticCompositionLocalOf<PreviewCache<PreviewKey, SelectionPreview>> {
    error("Missing workspace preview cache")
}

@Composable
private fun SelectionItem(selection: SelectedPhotos, index: Int, failed: Boolean, compact: Boolean) {
    val resolver = LocalContext.current.contentResolver
    val cache = LocalPreviews.current
    val key = PreviewKey(selection.previewId, index)
    var preview by remember(cache, key) { mutableStateOf<SelectionPreview?>(null) }
    LaunchedEffect(cache, key) {
        preview = cache.load(key) {
            withContext(Dispatchers.IO) {
                suspendCancellableCoroutine { continuation ->
                    val signal = CancellationSignal()
                    continuation.invokeOnCancellation { signal.cancel() }
                    continuation.resume(resolver.preview(selection.uriAt(index), signal))
                }
            }
        }
    }
    val name = preview?.name ?: "照片 ${index + 1}"
    val bitmap = preview?.bitmap
    Row(
        Modifier.then(if (compact) Modifier else Modifier.fillMaxWidth()),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Box(Modifier.size(if (compact) 56.dp else 80.dp), contentAlignment = Alignment.Center) {
            if (bitmap != null) Image(bitmap.asImageBitmap(), name, contentScale = ContentScale.Crop, modifier = Modifier.matchParentSize())
            else if (preview != null) Text("无预览", style = MaterialTheme.typography.labelSmall)
        }
        if (!compact) {
            Column {
                Text("${index + 1} · $name")
                if (failed) Text("备份失败", color = MaterialTheme.colorScheme.error)
            }
        }
    }
}

private fun ContentResolver.preview(uri: Uri, signal: CancellationSignal): SelectionPreview {
    val name = try {
        query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null, signal)?.use {
            if (it.moveToFirst()) it.getString(0) else null
        }
    } catch (_: RuntimeException) {
        null
    }
    val thumbnail = try {
        loadThumbnail(uri, Size(240, 240), signal)
    } catch (_: IOException) {
        null
    } catch (_: RuntimeException) {
        null
    }
    return SelectionPreview(name, thumbnail)
}
