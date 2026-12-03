package com.memolight.desktop

import java.awt.Color
import java.awt.image.BufferedImage
import java.nio.file.Path
import javax.imageio.ImageIO
import javax.swing.JEditorPane
import javax.swing.SwingUtilities
import javax.swing.event.HyperlinkEvent
import javax.swing.text.html.HTML
import javax.swing.text.html.HTMLDocument
import kotlin.math.abs
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class GuideReaderTest {
    @Test
    fun `guide images fit both window sizes and the canvas follows appearance`() {
        val content = GuideContent.load(MainResources.url("UserGuide/user-guide.html"))
        val palettes = mapOf(
            "light" to GuideAppearance(Color(0xFFFFFF), Color(0x1E2033), Color(0x595C72), Color(0x5749C5), Color(0xDFE1EB), 14),
            "dark" to GuideAppearance(Color(0x212232), Color(0xF2F1FA), Color(0xB6B5C9), Color(0xB7AFFF), Color(0x3B3D53), 14),
        )
        SwingUtilities.invokeAndWait {
            val reader = GuideReader(content) {}
            val guide = reader.viewport.view as JEditorPane
            for ((appearance, palette) in palettes) {
                reader.applyAppearance(palette)
                // Remove the page padding and, at desktop width, the side navigation.
                for ((width, guideWidth) in mapOf(430 to 386, 1040 to 816)) {
                    reader.setSize(guideWidth, 540)
                    reader.doLayout()
                    reader.viewport.doLayout()
                    guide.getPreferredSize()

                    val viewport = reader.viewport.extentSize
                    assertFalse(reader.horizontalScrollBar.isVisible, "$width $appearance horizontal scroll")
                    assertEquals(viewport.width, guide.width)
                    assertTrue(guide.minimumSize.width <= viewport.width, "$width $appearance guide exceeds viewport")
                    assertEquals(palette.paper, guide.background)
                    assertEquals(palette.paper, reader.verticalScrollBar.background)
                    assertEquals(palette.ink, guide.foreground)

                    val usable = viewport.width - guide.insets.left - guide.insets.right - 1
                    val images = (guide.document as HTMLDocument).getIterator(HTML.Tag.IMG)
                    var count = 0
                    while (images.isValid) {
                        val source = images.attributes.getAttribute(HTML.Attribute.SRC).toString()
                        val image = ImageIO.read(checkNotNull(MainResources.url("UserGuide/$source")))
                        val imgWidth = images.attributes.getAttribute(HTML.Attribute.WIDTH).toString().toInt()
                        val imgHeight = images.attributes.getAttribute(HTML.Attribute.HEIGHT).toString().toInt()
                        assertEquals(minOf(usable, image.width), imgWidth, source)
                        assertTrue(abs(imgHeight - image.height.toDouble() * imgWidth / image.width) <= 1, source)
                        count++
                        images.next()
                    }
                    assertEquals(6, count)
                    val painted = capture(reader, width, appearance)
                    val hasInk = (20 until 60).any { y ->
                        (15 until 170).any { x -> painted.getRGB(x, y) == palette.ink.rgb }
                    }
                    assertTrue(hasInk, "$width $appearance heading is painted with the matching foreground")
                }
            }
        }
    }

    @Test
    fun `encoded guide links navigate to the bundled heading`() {
        val content = GuideContent.load(MainResources.url("UserGuide/user-guide.html"))
        SwingUtilities.invokeAndWait {
            val reader = GuideReader(content) { error("An internal heading should stay in the guide") }
            reader.setSize(430, 540)
            reader.doLayout()
            reader.viewport.doLayout()
            val guide = reader.viewport.view as JEditorPane
            val href = "#%E5%9C%A8%E9%B8%BF%E8%92%99%E6%89%8B%E6%9C%BA%E4%B8%8A%E5%A4%87%E4%BB%BD"
            val target = (guide.document as HTMLDocument).getElement("在鸿蒙手机上备份")
            assertTrue(target.startOffset > 0)
            guide.fireHyperlinkUpdate(HyperlinkEvent(guide, HyperlinkEvent.EventType.ACTIVATED, null, href))
            assertEquals(target.startOffset, guide.caretPosition)
        }
    }

    private fun capture(reader: GuideReader, width: Int, appearance: String): BufferedImage {
        val directory = System.getenv("MEMOLIGHT_GUIDE_TEST_SNAPSHOTS")
        val image = BufferedImage(reader.width, reader.height, BufferedImage.TYPE_INT_RGB)
        val draw = image.createGraphics()
        try {
            reader.printAll(draw)
        } finally {
            draw.dispose()
        }
        if (directory != null) ImageIO.write(image, "png", Path.of(directory, "guide-$width-$appearance.png").toFile())
        return image
    }
}
