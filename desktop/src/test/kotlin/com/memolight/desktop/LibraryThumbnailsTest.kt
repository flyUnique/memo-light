package com.memolight.desktop

import java.nio.file.Files
import java.nio.file.Path
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertTrue
import org.junit.Assume.assumeTrue

class LibraryThumbnailsTest {
    @Test
    fun repeatedVisibleRowsShareOneDecodeButNeverAnEditedFile() {
        val file = Files.createTempFile("preview", ".png")
        val start = CountDownLatch(1)
        val reads = AtomicInteger()
        val workers = Executors.newFixedThreadPool(9)
        val cache = LibraryThumbnails {
            reads.incrementAndGet()
            Thread.sleep(30)
            null
        }
        try {
            Files.write(file, byteArrayOf(1, 2))
            val timestamp = Files.getLastModifiedTime(file)
            val pending = List(9) { workers.submit {
                assertTrue(start.await(2, TimeUnit.SECONDS))
                cache.read(file)
            } }
            start.countDown()
            pending.forEach { it.get(3, TimeUnit.SECONDS) }
            assertEquals(1, reads.get())
            Files.write(file, byteArrayOf(3, 4))
            Files.setLastModifiedTime(file, timestamp)
            cache.read(file)
            assertEquals(2, reads.get())
            Files.delete(file)
            cache.read(file)
            assertEquals(2, reads.get())
        } finally {
            workers.shutdownNow()
            Files.deleteIfExists(file)
        }
    }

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
