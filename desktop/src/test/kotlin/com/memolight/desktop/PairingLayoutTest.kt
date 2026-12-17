package com.memolight.desktop

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.ImageComposeScene
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.LayoutDirection
import java.time.Instant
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

class PairingLayoutTest {
    @get:Rule
    val temporary = TemporaryFolder()

    @OptIn(ExperimentalComposeUiApi::class)
    @Test
    fun pairingStagesKeepTheNextCardInPlace() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
        val workspace = DesktopWorkspace(scope, temporary.root.toPath())
        try {
            for ((width, scale) in listOf(816 to 1f, 456 to 1f, 456 to 1.4f)) {
                val waiting = PairingState(PairingPhase.WAITING, displayId = "A6C2D7", expiresAt = Instant.now().plusSeconds(90))
                val stages = listOf(PairingState(), PairingState(PairingPhase.STARTING), waiting,
                    waiting.copy(code = "sample", miniProgramCode = "sample-2"), waiting.copy(phase = PairingPhase.CONFIRMING))
                val heights = stages.map { pairing ->
                    var height = 0
                    val scene = ImageComposeScene(width, 1100, Density(1f, scale), LayoutDirection.Ltr) {
                        MaterialTheme(colorScheme = if (scale > 1) darkColorScheme() else lightColorScheme()) {
                            Column {
                                Box(Modifier.onSizeChanged { height = it.height }) {
                                    PairingCard(pairing, WorkspaceState(nearbyAvailable = true, nfcAvailable = true), workspace)
                                }
                            }
                        }
                    }
                    try {
                        scene.render().close()
                        assertTrue(height in 1..1099)
                        height
                    } finally {
                        scene.close()
                    }
                }
                assertEquals(1, heights.distinct().size, "$width dp at $scale, card heights $heights")
            }
        } finally {
            workspace.shutdown()
            scope.cancel()
        }
    }
}
