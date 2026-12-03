package com.memolight.windows

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Modifier
import androidx.compose.ui.awt.SwingPanel
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.dp
import java.awt.Color
import java.awt.Desktop
import java.awt.Dimension
import java.net.URI
import java.net.URL
import javax.imageio.ImageIO
import javax.swing.JEditorPane
import javax.swing.JScrollPane
import javax.swing.ScrollPaneConstants
import javax.swing.border.EmptyBorder
import javax.swing.event.HyperlinkEvent
import javax.swing.plaf.basic.BasicScrollBarUI
import javax.swing.text.Document
import javax.swing.text.SimpleAttributeSet
import javax.swing.text.html.HTML
import javax.swing.text.html.HTMLDocument
import javax.swing.text.html.HTMLEditorKit
import kotlin.math.roundToInt
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable
internal fun GuidePage() {
    val scope = rememberCoroutineScope()
    val content by produceState<GuideContent?>(null) {
        value = withContext(Dispatchers.IO) { GuideContent.load(MainResources.url("UserGuide/user-guide.html")) }
    }
    val colors = MaterialTheme.colorScheme
    val appearance = GuideAppearance(
        Color(colors.surface.toArgb()), Color(colors.onSurface.toArgb()), Color(colors.onSurfaceVariant.toArgb()),
        Color(colors.primary.toArgb()), Color(colors.outlineVariant.toArgb()),
        (MaterialTheme.typography.bodyMedium.fontSize.value * LocalDensity.current.fontScale).roundToInt(),
    )
    Column(Modifier.fillMaxSize().padding(22.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        PageTitle("使用指南")
        val loaded = content
        if (loaded == null) {
            Body("正在加载使用指南…")
        } else {
            SwingPanel(
                modifier = Modifier.fillMaxWidth().weight(1f),
                background = colors.surface,
                factory = {
                    GuideReader(loaded) { link ->
                        scope.launch(Dispatchers.IO) { runCatching { Desktop.getDesktop().browse(link) } }
                    }.apply { applyAppearance(appearance) }
                },
                update = { reader -> reader.applyAppearance(appearance) },
            )
        }
    }
}

internal data class GuideAppearance(
    val paper: Color,
    val ink: Color,
    val muted: Color,
    val link: Color,
    val line: Color,
    val fontSize: Int,
)

internal class GuideContent private constructor(
    val document: HTMLDocument,
    val imageSizes: Map<String, Dimension>,
) {
    companion object {
        /** Parses the bundled guide and reads the image headers away from the UI thread. */
        fun load(page: URL?): GuideContent {
            val kit = HTMLEditorKit()
            val document = kit.createDefaultDocument() as HTMLDocument
            val text = page?.let { runCatching { it.openStream().bufferedReader(Charsets.UTF_8).use { it.readText() } }.getOrNull() }
            val body = text?.substringAfter("<body>", "")?.substringBefore("</body>")?.takeIf { it.isNotBlank() }
                ?: "<p>无法加载使用指南。</p>"
            document.base = page
            document.putProperty(Document.StreamDescriptionProperty, page)
            // Swing uses its own stylesheet instead of importing the browser's modern CSS.
            kit.read("<html><body>${body.trim().removePrefix("<main>").removeSuffix("</main>")}</body></html>".reader(), document, 0)
            val sizes = mutableMapOf<String, Dimension>()
            val images = document.getIterator(HTML.Tag.IMG)
            while (page != null && images.isValid) {
                val source = images.attributes.getAttribute(HTML.Attribute.SRC) as? String
                if (source != null && source !in sizes) {
                    imageSize(URL(page, source))?.let { sizes[source] = it }
                }
                images.next()
            }
            return GuideContent(document, sizes)
        }

        private fun imageSize(url: URL): Dimension? = runCatching {
            url.openStream().use { source ->
                ImageIO.createImageInputStream(source)?.use { input ->
                    val readers = ImageIO.getImageReaders(input)
                    if (!readers.hasNext()) return null
                    val reader = readers.next()
                    try {
                        reader.input = input
                        Dimension(reader.getWidth(0), reader.getHeight(0))
                    } finally {
                        reader.dispose()
                    }
                }
            }
        }.getOrNull()
    }
}

/** Sizes figures against the viewport without replacing the document. */
internal class GuideReader(private val content: GuideContent, openLink: (URI) -> Unit) : JScrollPane() {
    private val guide = object : JEditorPane() {
        override fun getScrollableTracksViewportWidth() = true
    }.apply {
        isEditable = false
        editorKit = HTMLEditorKit()
        document = content.document
        border = EmptyBorder(16, 16, 20, 16)
        putClientProperty(JEditorPane.W3C_LENGTH_UNITS, true)
        accessibleContext.accessibleName = "光影拾记使用指南"
        addHyperlinkListener { event ->
            if (event.eventType != HyperlinkEvent.EventType.ACTIVATED) return@addHyperlinkListener
            val reference = event.description?.takeIf { it.startsWith("#") }
            if (reference != null) {
                val id = runCatching { URI.create(reference).fragment }.getOrNull()
                val heading = content.document.getElement(id) ?: return@addHyperlinkListener
                val location = modelToView2D(heading.startOffset)?.bounds ?: return@addHyperlinkListener
                location.height = visibleRect.height
                scrollRectToVisible(location)
                caretPosition = heading.startOffset
            } else {
                val target = event.url?.let { runCatching { it.toURI() }.getOrNull() }
                if (target?.scheme in setOf("http", "https") && target != null) openLink(target)
            }
        }
        caretPosition = 0
    }

    private var fittedWidth = 0
    private var currentAppearance: GuideAppearance? = null

    init {
        setViewportView(guide)
        border = EmptyBorder(0, 0, 0, 0)
        horizontalScrollBarPolicy = ScrollPaneConstants.HORIZONTAL_SCROLLBAR_NEVER
        verticalScrollBarPolicy = ScrollPaneConstants.VERTICAL_SCROLLBAR_ALWAYS
    }

    override fun doLayout() {
        super.doLayout()
        val available = viewport.extentSize.width - guide.insets.left - guide.insets.right - 1
        if (available <= 0 || available == fittedWidth) return
        fittedWidth = available
        val images = content.document.getIterator(HTML.Tag.IMG)
        while (images.isValid) {
            val source = images.attributes.getAttribute(HTML.Attribute.SRC) as? String
            val size = content.imageSizes[source]
            if (size != null) {
                val width = minOf(size.width, available)
                val height = (size.height * (width.toDouble() / size.width)).roundToInt().coerceAtLeast(1)
                val dimensions = SimpleAttributeSet().apply {
                    addAttribute(HTML.Attribute.WIDTH, width.toString())
                    addAttribute(HTML.Attribute.HEIGHT, height.toString())
                }
                content.document.setCharacterAttributes(images.startOffset, 1, dimensions, false)
            }
            images.next()
        }
    }

    fun applyAppearance(appearance: GuideAppearance) {
        if (currentAppearance == appearance) return
        currentAppearance = appearance
        guide.background = appearance.paper
        guide.foreground = appearance.ink
        viewport.background = appearance.paper
        verticalScrollBar.setUI(object : BasicScrollBarUI() {
            override fun configureScrollBarColors() {
                trackColor = appearance.paper
                trackHighlightColor = appearance.line
                thumbColor = appearance.muted
                thumbHighlightColor = appearance.muted
                thumbLightShadowColor = appearance.line
                thumbDarkShadowColor = appearance.paper
            }
        })
        verticalScrollBar.background = appearance.paper
        val stylesheet = content.document.styleSheet
        stylesheet.addRule("body { margin: 0; color: ${appearance.ink.css()}; font-family: sans-serif; font-size: ${appearance.fontSize}px; }")
        stylesheet.addRule("h1 { margin-top: 0; margin-bottom: 14px; }")
        stylesheet.addRule("h2 { margin-top: 24px; margin-bottom: 10px; }")
        stylesheet.addRule("p { margin-top: 8px; margin-bottom: 8px; }")
        stylesheet.addRule("li { margin-bottom: 5px; }")
        stylesheet.addRule("a { color: ${appearance.link.css()}; text-decoration: underline; }")
        stylesheet.addRule("em { color: ${appearance.muted.css()}; }")
        stylesheet.addRule("table { width: 100%; margin-top: 8px; margin-bottom: 8px; }")
        stylesheet.addRule("td, th { border: 1px solid ${appearance.line.css()}; padding: 6px; text-align: left; vertical-align: top; }")
        // Swing text views cache inherited colors and need a document change to refresh them.
        content.document.setCharacterAttributes(0, content.document.length, SimpleAttributeSet.EMPTY, false)
        guide.revalidate()
        guide.repaint()
    }

    private fun Color.css() = "#" + (rgb and 0xFFFFFF).toString(16).padStart(6, '0')
}
