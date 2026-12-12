package com.memolight.desktop

import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.runInterruptible

@Composable
internal fun SelectionPreview(
    selection: DesktopSelection,
    thumbnails: LibraryThumbnails,
    failed: List<Int> = emptyList(),
) = key(selection) {
    var expanded by remember() { mutableStateOf(false) }
    val files = selection.files
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        if (expanded) {
            val failures = remember(failed) { failed.toSet() }
            LazyColumn(Modifier.heightIn(max = 240.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                itemsIndexed(files) { index, _ ->
                    SelectionItem(selection, thumbnails, index, index in failures)
                }
            }
        } else {
            SelectionItem(selection, thumbnails, 0, 0 in failed)
        }
        if (files.size > 1) {
            TextButton({ expanded = !expanded }) { Text(if (expanded) "收起选片" else "查看已选 ${files.size} 张") }
        }
    }
}

@Composable
private fun SelectionItem(selection: DesktopSelection, thumbnails: LibraryThumbnails, index: Int, failed: Boolean) {
    val file = selection.files[index]
    var visible by remember(file) { mutableStateOf(false) }
    val bitmap by produceState<ImageBitmap?>(null, file, thumbnails, visible) {
        val version = selection.version(index)
        value = if (visible && version != null) runInterruptible(thumbnailDispatcher) {
            thumbnails.read(file, version)
        } else null
    }
    Row(Modifier.onGloballyPositioned { visible = it.boundsInRoot().height > 0f },
        horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.size(64.dp, 48.dp).clip(RoundedCornerShape(8.dp)).background(MaterialTheme.colorScheme.secondaryContainer),
            contentAlignment = Alignment.Center) {
            val preview = bitmap
            if (preview != null) Image(preview, null, Modifier.size(64.dp, 48.dp), contentScale = ContentScale.Crop)
            else Text(file.fileName.toString().substringAfterLast('.', "").take(4).uppercase(),
                style = MaterialTheme.typography.labelSmall)
        }
        Text("${index + 1}. ${file.fileName}" + if (failed) " · 失败" else "")
    }
}
