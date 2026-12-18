package com.memolight.android.ui

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.text.format.Formatter
import android.util.LruCache
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.material3.Card
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.memolight.android.R
import com.memolight.android.backup.LibraryPhoto
import com.memolight.android.backup.LibraryFeedback
import kotlinx.coroutines.delay
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

private val thumbnails = object : LruCache<String, Bitmap>(8 * 1024 * 1024) {
    override fun sizeOf(key: String, value: Bitmap): Int = value.allocationByteCount
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun LibraryPage(
    photos: List<LibraryPhoto>,
    loading: Boolean,
    loadFailed: Boolean,
    unreadable: Int,
    feedback: LibraryFeedback?,
    dismiss: (LibraryFeedback) -> Unit,
    retry: () -> Unit,
    preview: (LibraryPhoto) -> Unit,
    share: (LibraryPhoto) -> Unit,
    export: (LibraryPhoto) -> Unit,
) {
    if (feedback != null) {
        LaunchedEffect(feedback) {
            delay(if (feedback.failed) 6000L else 3500L)
            dismiss(feedback)
        }
        Text(
            "${feedback.message} ${feedback.photo.name}",
            modifier = Modifier.padding(horizontal = 20.dp).semantics { liveRegion = LiveRegionMode.Polite },
            color = if (feedback.failed) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurface,
            maxLines = 3,
            overflow = TextOverflow.Ellipsis,
        )
    }
    val grid = rememberLazyGridState()
    LazyVerticalGrid(
        state = grid,
        columns = GridCells.Adaptive(156.dp * LocalDensity.current.fontScale.coerceAtLeast(1f)),
        modifier = Modifier.fillMaxSize().shortPageFeedback(grid),
        contentPadding = PaddingValues(start = 20.dp, top = 8.dp, end = 20.dp, bottom = 20.dp),
        horizontalArrangement = Arrangement.spacedBy(12.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        item(span = { GridItemSpan(maxLineSpan) }) {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(
                    when {
                        loading && photos.isEmpty() -> "正在读取备份库…"
                        loadFailed && photos.isEmpty() -> "无法读取备份库"
                        unreadable > 0 -> "已显示 ${photos.size} 张，另有 $unreadable 条记录无法读取"
                        photos.isEmpty() -> "还没有备份的照片"
                        else -> "已备份 ${photos.size} 张照片"
                    },
                    style = MaterialTheme.typography.titleLarge,
                )
                if (!loading && !loadFailed && unreadable == 0 && photos.isEmpty()) Text("收到的照片会在这里显示。")
                if (loadFailed) {
                    if (photos.isNotEmpty()) Text("无法更新备份库。")
                }
                if (loadFailed || unreadable > 0) {
                    TextButton(onClick = retry, enabled = !loading) { Text("重新读取") }
                }
            }
        }
        items(photos, key = { it.file.path }) { photo ->
            Card {
                Thumbnail(photo, onClick = { preview(photo) })
                Column(Modifier.padding(horizontal = 10.dp, vertical = 6.dp)) {
                    Text(photo.name, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    Text(
                        Formatter.formatFileSize(LocalContext.current, photo.byteCount),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    if (feedback?.photo == photo && feedback.failed) {
                        Text(feedback.message, color = MaterialTheme.colorScheme.error)
                    }
                    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        TextButton(onClick = { share(photo) }) { Text("分享照片") }
                        TextButton(onClick = { export(photo) }) { Text("导出照片") }
                    }
                }
            }
        }
    }
}

@Composable
private fun Thumbnail(photo: LibraryPhoto, onClick: () -> Unit) {
    val file = photo.file
    var bitmap by remember(file) { mutableStateOf(thumbnails.get(file.path)) }
    LaunchedEffect(file) {
        if (bitmap == null) bitmap = withContext(Dispatchers.IO) {
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(file.path, bounds)
            var sample = 1
            while (maxOf(bounds.outWidth, bounds.outHeight) / sample > 384) sample *= 2
            val options = BitmapFactory.Options().apply { inSampleSize = sample }
            BitmapFactory.decodeFile(file.path, options)?.also { thumbnails.put(file.path, it) }
        }
    }
    Box(
        Modifier.fillMaxWidth().aspectRatio(1.25f).background(MaterialTheme.colorScheme.surfaceVariant)
            .clickable(onClickLabel = "预览照片", role = Role.Button, onClick = onClick),
        contentAlignment = Alignment.Center,
    ) {
        val image = bitmap
        if (image == null) {
            Icon(painterResource(R.drawable.photos), contentDescription = photo.name)
        } else {
            Image(image.asImageBitmap(), contentDescription = photo.name, modifier = Modifier.fillMaxSize(), contentScale = ContentScale.Fit)
        }
    }
}
