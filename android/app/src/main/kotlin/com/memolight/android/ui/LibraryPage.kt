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
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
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
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.memolight.android.R
import com.memolight.android.backup.LibraryPhoto
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

private val thumbnails = object : LruCache<String, Bitmap>(8 * 1024 * 1024) {
    override fun sizeOf(key: String, value: Bitmap): Int = value.allocationByteCount
}

@Composable
internal fun LibraryPage(
    photos: List<LibraryPhoto>,
    loading: Boolean,
    loadFailed: Boolean,
    message: String?,
    retry: () -> Unit,
    preview: (LibraryPhoto) -> Unit,
    share: (LibraryPhoto) -> Unit,
    export: (LibraryPhoto) -> Unit,
) {
    LazyVerticalGrid(
        columns = GridCells.Adaptive(144.dp),
        modifier = Modifier.fillMaxSize(),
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
                        photos.isEmpty() -> "还没有备份的照片"
                        else -> "已备份 ${photos.size} 张照片"
                    },
                    style = MaterialTheme.typography.titleLarge,
                )
                if (!loading && !loadFailed && photos.isEmpty()) Text("收到的照片会在这里显示。")
                if (loadFailed) {
                    if (photos.isNotEmpty()) Text("无法更新备份库。")
                    TextButton(onClick = retry) { Text("重试") }
                }
                if (message != null) Text(message)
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
                    TextButton(onClick = { share(photo) }) { Text("分享照片") }
                    TextButton(onClick = { export(photo) }) { Text("导出照片") }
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
            .clickable(onClickLabel = "查看照片", role = Role.Button, onClick = onClick),
        contentAlignment = Alignment.Center,
    ) {
        val image = bitmap
        if (image == null) {
            Icon(painterResource(R.drawable.photos), contentDescription = photo.name)
        } else {
            Image(image.asImageBitmap(), contentDescription = photo.name, modifier = Modifier.fillMaxSize(), contentScale = ContentScale.Crop)
        }
    }
}
