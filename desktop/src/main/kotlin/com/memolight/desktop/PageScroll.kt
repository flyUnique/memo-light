package com.memolight.desktop

import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.VerticalScrollbar
import androidx.compose.foundation.defaultScrollbarStyle
import androidx.compose.foundation.gestures.scrollBy
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.grid.LazyGridState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.rememberScrollbarAdapter
import androidx.compose.foundation.v2.ScrollbarAdapter
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import kotlin.math.abs
import kotlin.math.ceil

@Composable
internal fun PageColumn(
    modifier: Modifier = Modifier,
    scroll: ScrollState = rememberScrollState(),
    content: @Composable ColumnScope.() -> Unit,
) {
    Box(modifier.fillMaxSize()) {
        Column(
            Modifier.fillMaxSize().verticalScroll(scroll).padding(22.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp),
            content = content,
        )
        PageScrollbar(rememberScrollbarAdapter(scroll))
    }
}

// The thumb occupies the existing page margin so cards keep the same width at either edge.
@Composable
internal fun BoxScope.PageScrollbar(adapter: ScrollbarAdapter) {
    val colors = MaterialTheme.colorScheme
    VerticalScrollbar(
        adapter = adapter,
        modifier = Modifier.align(Alignment.CenterEnd).padding(end = 3.dp, top = 8.dp, bottom = 8.dp).fillMaxHeight(),
        style = defaultScrollbarStyle().copy(
            thickness = 10.dp,
            minimalHeight = 32.dp,
            unhoverColor = colors.onSurfaceVariant.copy(alpha = 0.68f),
            hoverColor = colors.primary,
        ),
    )
}

// Compose's grid adapter assumes one slot per item. The title and optional status
// each take a full row. Keep the real row indices when dragging across columns.
internal class LibraryScrollbar(
    private val grid: LazyGridState,
    private val headers: Int,
) : ScrollbarAdapter {
    private val layout get() = grid.layoutInfo
    override val viewportSize get() = layout.viewportSize.height.toDouble()

    private val rowStride: Double
        get() {
            val visible = layout.visibleItemsInfo
            val first = visible.firstOrNull() ?: return 1.0
            val last = visible.last()
            val height = last.offset.y + last.size.height - first.offset.y + layout.mainAxisItemSpacing
            return height.toDouble() / (last.row - first.row + 1)
        }

    override val contentSize: Double
        get() {
            if (!grid.canScrollForward && !grid.canScrollBackward) return viewportSize
            val rows = headers + ceil((layout.totalItemsCount - headers).toDouble() / layout.maxSpan)
            return (rows * rowStride - layout.mainAxisItemSpacing).coerceAtLeast(viewportSize + 1)
        }

    private val end get() = contentSize - viewportSize

    override val scrollOffset: Double
        get() {
            val first = layout.visibleItemsInfo.firstOrNull() ?: return 0.0
            if (!grid.canScrollForward) return end
            return (first.row * rowStride - first.offset.y).coerceIn(0.0, end)
        }

    override suspend fun scrollTo(scrollOffset: Double) {
        val last = layout.totalItemsCount - 1
        if (last < 0) return
        val delta = scrollOffset - this.scrollOffset
        when {
            scrollOffset <= 0.5 -> grid.scrollToItem(0)
            scrollOffset >= end - 0.5 -> grid.scrollToItem(last)
            abs(delta) <= viewportSize -> grid.scrollBy(delta.toFloat())
            else -> {
                val stride = rowStride
                val row = (scrollOffset / stride).toInt()
                val index = if (row < headers) row else headers + (row - headers) * layout.maxSpan
                grid.scrollToItem(index.coerceAtMost(last), (scrollOffset - row * stride).toInt())
            }
        }
    }
}
