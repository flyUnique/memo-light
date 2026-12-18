package com.memolight.android.ui

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.gestures.ScrollableDefaults
import androidx.compose.foundation.gestures.ScrollableState
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.overscroll
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.unit.Velocity
import androidx.compose.ui.unit.dp

@Composable
internal fun Modifier.pageScroll(state: ScrollState = rememberScrollState()): Modifier =
    fillMaxSize().imePadding().shortPageFeedback(state).verticalScroll(state)
        .padding(horizontal = 20.dp, vertical = 8.dp)

// Foundation skips the platform edge effect when the scroll range is zero.
// Let the page and its controls handle each drag first, including text selection.
@OptIn(ExperimentalFoundationApi::class)
@Composable
internal fun Modifier.shortPageFeedback(state: ScrollableState): Modifier {
    val fits by remember(state) {
        derivedStateOf { !state.canScrollForward && !state.canScrollBackward }
    }
    if (!fits) return this

    val effect = ScrollableDefaults.overscrollEffect()
    val connection = remember(effect) {
        object : NestedScrollConnection {
            override fun onPostScroll(consumed: Offset, available: Offset, source: NestedScrollSource): Offset {
                if (source != NestedScrollSource.UserInput || available.y == 0f) return Offset.Zero
                return effect.applyToScroll(Offset(0f, available.y), source) { Offset.Zero }
            }

            override suspend fun onPostFling(consumed: Velocity, available: Velocity): Velocity {
                effect.applyToFling(Velocity.Zero) { Velocity.Zero }
                return Velocity.Zero
            }
        }
    }
    return overscroll(effect).nestedScroll(connection)
}
