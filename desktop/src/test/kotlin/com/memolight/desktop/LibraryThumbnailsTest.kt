package com.memolight.desktop

import java.nio.file.Files
import java.nio.file.Path
import kotlin.test.Test
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import org.junit.Assume.assumeTrue

class LibraryThumbnailsTest {
    @Test
    fun ubuntuRendersAnActualHeicThumbnailWhenTheSystemDecoderIsInstalled() {
        assumeTrue(System.getProperty("os.name") == "Linux")
        assumeTrue(Files.isExecutable(Path.of("/usr/bin/heif-thumbnailer")))
        val file = Files.createTempFile("memolight-heic-fixture", ".heic")
        try {
            requireNotNull(javaClass.getResourceAsStream("/storage/lake-heic-test.heic")).use { sample ->
                Files.newOutputStream(file).use { sample.copyTo(it) }
            }
            val result = assertNotNull(readHeifThumbnail(file))
            assertTrue(result.width in 1..384 && result.height in 1..384)
        } finally {
            Files.deleteIfExists(file)
        }
    }
}
