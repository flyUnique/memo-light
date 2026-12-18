package com.memolight.desktop

import androidx.compose.foundation.ScrollState
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.ImageComposeScene
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.pointer.PointerEventType
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.LayoutDirection
import com.memolight.desktop.storage.LibraryPhoto
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import org.junit.Rule
import org.junit.rules.TemporaryFolder

@OptIn(ExperimentalComposeUiApi::class)
class PageScrollTest {
    @get:Rule
    val temporary = TemporaryFolder()

    @Test
    fun draggingSettingsThumbReachesBothEndsWithoutLosingDraft() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
        val workspace = DesktopWorkspace(scope, temporary.root.toPath())
        try {
            for ((width, scale) in listOf(816 to 1f, 456 to 1.4f)) {
                val scroll = ScrollState(0)
                val relay = RelayDraft("draft.example.org", 443)
                val tailnet = TailnetDraft("")
                val scene = ImageComposeScene(width, 480, Density(1f, scale), LayoutDirection.Ltr) {
                    MaterialTheme(colorScheme = if (scale > 1) darkColorScheme() else lightColorScheme()) {
                        SettingsPage(WorkspaceState(settingsLoaded = true), workspace, tailnet, relay, {}, scroll)
                    }
                }
                try {
                    scene.render().close()
                    scene.render().close()
                    assertTrue(scroll.maxValue in 1 until Int.MAX_VALUE)
                    scene.dragThumb(width, 24f, 456f)
                    assertEquals(scroll.maxValue, scroll.value, "bottom at width $width")
                    scene.dragThumb(width, 456f, 24f)
                    assertEquals(0, scroll.value, "top at width $width")
                    assertEquals("draft.example.org", relay.host)
                } finally {
                    scene.close()
                }
            }
        } finally {
            workspace.shutdown()
            scope.cancel()
        }
    }

    @Test
    fun draggingGridThumbLoadsTheLastPhotoBeyondTheFullWidthTitle() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
        val workspace = DesktopWorkspace(scope, temporary.root.toPath())
        try {
            val photos = List(41) { LibraryPhoto("$it.jpg", temporary.newFile("$it.jpg").toPath(), 0L) }
            for ((width, feedback) in listOf(456 to null, 650 to null, 816 to "读取部分照片失败", 1060 to null)) {
                val last = CountDownLatch(1)
                val thumbnails = LibraryThumbnails { file ->
                    if (file == photos.last().file) last.countDown()
                    null
                }
                val state = WorkspaceState(settingsLoaded = true, photos = photos, libraryFeedback = feedback)
                val scene = ImageComposeScene(width, 480, Density(1f), LayoutDirection.Ltr) {
                    MaterialTheme { LibraryPage(state, workspace, thumbnails) }
                }
                try {
                    scene.render().close()
                    scene.render().close()
                    assertEquals(1L, last.count)
                    scene.dragThumb(width, 24f, 475f)
                    assertTrue(last.await(3, TimeUnit.SECONDS), "Last row missing at width $width")
                } finally {
                    scene.close()
                }
            }
        } finally {
            workspace.shutdown()
            scope.cancel()
        }
    }

    private fun ImageComposeScene.dragThumb(width: Int, start: Float, end: Float) {
        fun move(type: PointerEventType, y: Float) {
            sendPointerEvent(type, Offset(width - 8f, y))
            render().close()
        }
        move(PointerEventType.Press, start)
        move(PointerEventType.Move, (start + end) / 2)
        move(PointerEventType.Move, end)
        move(PointerEventType.Release, end)
    }
}
