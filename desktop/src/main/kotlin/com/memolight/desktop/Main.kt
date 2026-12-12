package com.memolight.desktop

import androidx.compose.foundation.Image
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.background
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.produceState
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toComposeImageBitmap
import androidx.compose.ui.graphics.painter.BitmapPainter
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Window
import androidx.compose.ui.window.application
import androidx.compose.ui.window.rememberWindowState
import java.awt.Dimension
import javax.imageio.ImageIO
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@OptIn(ExperimentalLayoutApi::class)
fun main() = application {
    val icon by produceState<BitmapPainter?>(null) {
        val bitmap = withContext(Dispatchers.IO) {
            MainResources.url("Brand/app_icon.png")?.let { ImageIO.read(it)?.toComposeImageBitmap() }
        }
        value = bitmap?.let(::BitmapPainter)
    }
    Window(
        onCloseRequest = {},
        state = rememberWindowState(size = DpSize(1040.dp, 760.dp)),
        title = "光影拾记",
        icon = icon,
    ) {
        val scope = rememberCoroutineScope()
        val workspace = remember {
            val paths = desktopPaths()
            DesktopWorkspace(scope, paths.data, cache = paths.cache)
        }
        val state by workspace.state.collectAsState()
        val frame = window
        var closing by remember { mutableStateOf(false) }
        var code by remember { mutableStateOf("") }
        LaunchedEffect(state.pairing == null) {
            if (state.pairing == null) code = ""
        }
        val settings = state.settings
        val tailnet = remember(settings.tailnetAddress) { TailnetDraft(settings.tailnetAddress) }
        val relay = remember(settings.relayHost, settings.relayPort, settings.relayKey) {
            RelayDraft(settings.relayHost, settings.relayPort)
        }
        val thumbnails = remember(settings.folder, settings.folderIdentity) { LibraryThumbnails() }
        val settingsScroll = rememberScrollState()
        val selectFolder: () -> Unit = {
            scope.launch {
                try {
                    chooseFolder(frame)?.let(workspace::saveFolder)
                } catch (error: kotlinx.coroutines.CancellationException) {
                    throw error
                } catch (_: Exception) {
                    workspace.show("无法打开文件夹选择器。")
                }
            }
        }

        androidx.compose.runtime.DisposableEffect(frame) {
            frame.minimumSize = Dimension(430, 510)
            val listener = object : java.awt.event.WindowAdapter() {
                override fun windowClosing(event: java.awt.event.WindowEvent) {
                    if (closing) return
                    closing = true
                    scope.launch {
                        try { workspace.shutdown() } finally { exitApplication() }
                    }
                }
            }
            frame.addWindowListener(listener)
            onDispose { frame.removeWindowListener(listener) }
        }

        val appearance by produceState(LinuxAppearance()) {
            if (System.getProperty("os.name") == "Linux") {
                linuxAppearance().collect { value = it }
            }
        }
        val useDark = appearance.dark ?: isSystemInDarkTheme()
        val density = LocalDensity.current
        val fontScale = appearance.fontScale ?: density.fontScale
        val pageContent: @Composable () -> Unit = {
            DesktopPage(state, workspace, code, { code = it }, tailnet, relay, thumbnails, selectFolder, {
                scope.launch {
                    try {
                        workspace.setSelection(choosePhotos(frame))
                    } catch (error: kotlinx.coroutines.CancellationException) {
                        throw error
                    } catch (_: Exception) {
                        workspace.show("无法打开照片选择器，请重试。")
                    }
                }
            }, settingsScroll)
        }
        CompositionLocalProvider(LocalDensity provides Density(density.density, fontScale)) {
            MaterialTheme(colorScheme = if (useDark) darkPalette else lightPalette) {
                Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
                    BoxWithConstraints {
                        if (maxWidth >= 760.dp) {
                            Row(Modifier.fillMaxSize()) {
                                Column(
                                    Modifier.width(180.dp).fillMaxHeight().background(MaterialTheme.colorScheme.surface)
                                        .padding(14.dp),
                                    verticalArrangement = Arrangement.spacedBy(8.dp),
                                ) {
                                    Row(
                                        Modifier.padding(vertical = 10.dp),
                                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                                        verticalAlignment = Alignment.CenterVertically,
                                    ) {
                                        icon?.let { Image(it, null, Modifier.size(32.dp)) }
                                        Text("光影拾记", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Bold)
                                    }
                                    for (page in Page.entries) NavItem(page, state, workspace)
                                }
                                Box(Modifier.weight(1f)) { pageContent() }
                            }
                        } else {
                            Column {
                                FlowRow(
                                    Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.surface).padding(10.dp),
                                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                                    verticalArrangement = Arrangement.spacedBy(4.dp),
                                ) {
                                    for (page in Page.entries) NavItem(page, state, workspace, compact = true)
                                }
                                Box(Modifier.weight(1f)) { pageContent() }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun NavItem(page: Page, state: WorkspaceState, workspace: DesktopWorkspace, compact: Boolean = false) {
    val selected = state.page == page
    val modifier = if (compact) Modifier.heightIn(min = 44.dp) else Modifier.fillMaxWidth().heightIn(min = 44.dp)
    val shape = RoundedCornerShape(10.dp)
    if (selected) Button(
        { workspace.navigate(page) }, modifier, shape = shape,
        colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.secondaryContainer,
            contentColor = MaterialTheme.colorScheme.onSecondaryContainer),
    ) { Text(page.title) }
    else OutlinedButton({ workspace.navigate(page) }, modifier, shape = shape) { Text(page.title) }
}

@Composable
internal fun DesktopPage(
    state: WorkspaceState,
    workspace: DesktopWorkspace,
    code: String,
    editCode: (String) -> Unit,
    tailnet: TailnetDraft,
    relay: RelayDraft,
    thumbnails: LibraryThumbnails,
    chooseFolder: () -> Unit,
    choosePhotos: () -> Unit,
    settingsScroll: ScrollState,
) {
    Column(Modifier.fillMaxSize()) {
        val incoming = state.incoming
        var openRequest by remember(incoming) { mutableStateOf(false) }
        var revealDevice by remember { mutableStateOf<Int?>(null) }
        if (state.page != Page.WORKBENCH && incoming != null) {
            IncomingRequestBanner(incoming, state.label(incoming.id)) {
                openRequest = true
                workspace.navigate(Page.WORKBENCH)
            }
        } else if (incoming == null && state.expiredRequest != null) {
            val id = state.expiredRequest
            RequestBanner("${state.label(id)} · ${DevicePhase.TIMED_OUT.title}", "查看设备") {
                revealDevice = id
                workspace.viewExpiredRequest(id)
            }
        }
        Box(Modifier.weight(1f)) {
            when (state.page) {
                Page.WORKBENCH -> WorkbenchPage(state, workspace, code, editCode, chooseFolder, choosePhotos,
                    thumbnails = thumbnails, openRequest = openRequest, revealDevice = revealDevice, opened = { openRequest = false; revealDevice = null })
                Page.LIBRARY -> LibraryPage(state, workspace, thumbnails)
                Page.SETTINGS -> SettingsPage(state, workspace, tailnet, relay, chooseFolder, settingsScroll)
                Page.GUIDE -> GuidePage()
            }
        }
    }
}

@Composable
internal fun IncomingRequestBanner(incoming: Incoming, label: String, open: () -> Unit) {
    RequestBanner("$label 请求发送 ${incoming.count} 张照片。", "查看接收请求", incoming, open)
}

@OptIn(androidx.compose.foundation.layout.ExperimentalLayoutApi::class)
@Composable
private fun RequestBanner(message: String, action: String, incoming: Incoming? = null, open: () -> Unit) {
    Surface(
        Modifier.fillMaxWidth().padding(start = 22.dp, end = 22.dp, top = 16.dp),
        color = MaterialTheme.colorScheme.secondaryContainer,
        shape = RoundedCornerShape(12.dp),
    ) {
        FlowRow(Modifier.padding(horizontal = 14.dp, vertical = 6.dp),
            horizontalArrangement = Arrangement.SpaceBetween) {
            Column(Modifier.heightIn(min = 44.dp)) {
                Text(message,
                    Modifier.semantics { liveRegion = LiveRegionMode.Polite },
                    color = MaterialTheme.colorScheme.onSecondaryContainer)
                if (incoming != null) ReviewTime(incoming)
            }
            Button(open) { Text(action) }
        }
    }
}

internal object MainResources {
    fun url(name: String): java.net.URL? = MainResources::class.java.classLoader.getResource(name)
}

private val lightPalette = lightColorScheme(
    primary = Color(0xff5749c5), onPrimary = Color.White,
    secondaryContainer = Color(0xffeeebfb), onSecondaryContainer = Color(0xff45389e),
    background = Color(0xfff4f5f9), surface = Color.White, onSurface = Color(0xff1e2033),
    onBackground = Color(0xff1e2033), onSurfaceVariant = Color(0xff595c72),
    outline = Color(0xff76788b), outlineVariant = Color(0xffe0ddec),
)
private val darkPalette = darkColorScheme(
    primary = Color(0xffb7afff), onPrimary = Color(0xff2b2167),
    secondaryContainer = Color(0xff322e50), onSecondaryContainer = Color(0xffded9ff),
    background = Color(0xff151622), surface = Color(0xff212232), onSurface = Color(0xfff2f1fa),
    onBackground = Color(0xfff2f1fa), onSurfaceVariant = Color(0xffb6b5c9),
    outline = Color(0xff9899ad), outlineVariant = Color(0xff3b3d53),
)
