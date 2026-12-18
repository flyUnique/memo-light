package com.memolight.desktop.storage

import com.memolight.protocol.BackupPhoto
import com.memolight.protocol.PhotoException
import com.memolight.protocol.PhotoFailure
import java.awt.image.BufferedImage
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.nio.file.Files
import java.nio.file.Path
import java.security.MessageDigest
import java.util.HexFormat
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import javax.imageio.ImageIO
import kotlin.io.path.createTempDirectory
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class DesktopLibraryTest {
    @Test
    fun restoringAMissingLibraryNeverCreatesAReplacement() = withLibrary { directory, _ ->
        val moved = directory.resolve("not-mounted/Memolight")
        val library = DesktopLibrary(moved, directory.resolve("cache"))
        val contents = photo("jpeg")
        val metadata = descriptor(contents)
        assertFailsWith<PhotoException> { library.listing() }
        assertFailsWith<PhotoException> { library.contains(metadata) }
        assertFailsWith<PhotoException> { library.store(metadata) { it.write(contents) } }
        assertFalse(Files.exists(moved.parent))
    }

    @Test
    fun losingFormatMarkerCannotTurnAnExistingLibraryIntoANewOne() = withLibrary { directory, library ->
        val marker = directory.resolve("library/.memolight-format")
        library.validate()
        Files.delete(marker)
        assertFailsWith<PhotoException> { library.listing() }
        assertFalse(Files.exists(marker))
    }

    @Test
    fun movingTheSavedLibraryAndReusingThePathNeverWritesIntoTheOtherLibrary() = withLibrary { directory, original ->
        val path = directory.resolve("library")
        val cache = directory.resolve("cache")
        val restored = DesktopLibrary(path, cache, original.validate())
        val contents = photo("jpeg")
        val item = descriptor(contents)
        assertTrue(original.store(item) { it.write(contents) })
        val revision = original.revision
        assertFalse(original.store(item) { it.write(contents) })
        assertEquals(revision, original.revision)
        Files.move(path, directory.resolve("removed"))
        val replacement = DesktopLibrary(path, cache).apply { initialize() }
        assertFailsWith<PhotoException> { restored.listing() }
        assertFailsWith<PhotoException> { restored.contains(item) }
        assertFailsWith<PhotoException> { restored.store(item) { it.write(contents) } }
        assertTrue(replacement.list().isEmpty())
        assertTrue(DesktopLibrary(directory.resolve("removed"), cache).contains(item))
    }

    @Test
    fun readOnlyLibraryRemainsBrowsableButCannotReceive() = withLibrary { directory, library ->
        val root = directory.resolve("library")
        if (!Files.getFileStore(root).supportsFileAttributeView("posix")) return@withLibrary
        val original = Files.getPosixFilePermissions(root)
        try {
            Files.setPosixFilePermissions(root, java.nio.file.attribute.PosixFilePermissions.fromString("r-xr-xr-x"))
            if (!Files.isWritable(root)) {
                assertTrue(library.list().isEmpty())
                assertFailsWith<PhotoException> { library.validate(requireWritable = true) }
                val data = photo("jpeg")
                assertFailsWith<PhotoException> { library.store(descriptor(data)) { it.write(data) } }
                assertTrue(library.list().isEmpty())
            }
        } finally {
            Files.setPosixFilePermissions(root, original)
        }
    }

    @Test
    fun stagingFailureIsLocalAndListingHonorsCancellation() = withLibrary { directory, library ->
        val contents = photo("jpeg")
        library.store(descriptor(contents)) { it.write(contents) }
        assertFailsWith<java.util.concurrent.CancellationException> {
            library.listing { throw java.util.concurrent.CancellationException() }
        }
        val source = Files.write(directory.resolve("original.jpg"), contents)
        val invalidCache = DesktopLibrary(directory.resolve("library"), source)
        assertEquals(PhotoFailure.STAGING, assertFailsWith<PhotoException> { invalidCache.prepare(source) {} }.failure)
        assertEquals(PhotoFailure.SOURCE, assertFailsWith<PhotoException> { library.prepare(directory.resolve("absent")) {} }.failure)
    }

    @Test
    fun snapshotRemainsStableAndRenamedReplayUsesFirstDisplayName() = withLibrary { directory, library ->
        val source = directory.resolve("原件.png")
        val contents = photo("png")
        Files.write(source, contents)
        library.prepare(source) {}.use { prepared ->
            Files.write(source, byteArrayOf(1, 2, 3))
            assertContentEquals(contents, prepared.open().use { it.readAllBytes() })
            assertTrue(library.store(prepared.photo) { output -> prepared.open().use { it.copyTo(output) } })
            val renamed = prepared.photo.copy(displayName = "改名.png")
            assertTrue(library.contains(renamed))
            assertFalse(library.store(renamed) { it.write(contents) })
            val record = library.list().single()
            assertEquals("原件.png", record.name)
            assertEquals(contents.size.toLong(), record.byteCount)
            assertContentEquals(contents, Files.readAllBytes(record.file))
        }
        assertContentEquals(byteArrayOf(1, 2, 3), Files.readAllBytes(source))
        assertEquals(0L, Files.list(directory.resolve("cache")).use { it.count() })
    }

    @Test
    fun pngWithTrailingContentIsNeitherPreparedNorPublished() = withLibrary { directory, library ->
        val source = directory.resolve("photo.jpg")
        val png = photo("png")
        val end = png.copyOfRange(png.size - 12, png.size)
        for (bad in listOf(png + end, png + "extra".toByteArray(), png.copyOf(33) + end, png.copyOf(png.size - 1))) {
            Files.write(source, bad)
            assertEquals(PhotoFailure.UNSUPPORTED, assertFailsWith<PhotoException> {
                library.prepare(source) {}.close()
            }.failure)
            assertContentEquals(bad, Files.readAllBytes(source))
            assertEquals(0L, Files.list(directory.resolve("cache")).use { it.count() })
            assertEquals(PhotoFailure.UNSUPPORTED, assertFailsWith<PhotoException> {
                library.store(descriptor(bad)) { it.write(bad) }
            }.failure)
        }
        assertTrue(library.list().isEmpty())
    }

    @Test
    fun partialAndMalformedFilesNeverBecomeVisible() = withLibrary { directory, library ->
        val contents = photo("jpeg")
        val metadata = descriptor(contents)
        val disconnected = IOException("test interrupted body")
        val observed = assertFailsWith<IOException> {
            library.store(metadata) { output ->
                output.write(contents, 0, contents.size / 2)
                throw disconnected
            }
        }
        assertTrue(observed === disconnected)
        assertEquals(PhotoFailure.INTEGRITY, assertFailsWith<PhotoException> {
            library.store(metadata) { it.write(contents.copyOf(contents.size / 2)) }
        }.failure)
        for (invalid in listOf(
            contents.copyOf(contents.size - 2),
            photo("png").let { it.copyOf(it.size - 12) },
            byteArrayOf(0, 0, 0, 24, 102, 116, 121, 112, 104, 101, 105, 99, 0, 0, 0, 0),
        )) {
            assertEquals(PhotoFailure.UNSUPPORTED, assertFailsWith<PhotoException> {
                library.store(descriptor(invalid)) { it.write(invalid) }
            }.failure)
        }
        assertTrue(library.list().isEmpty())
        assertTrue(Files.list(directory.resolve("library")).use { entries ->
            entries.noneMatch { it.fileName.toString().startsWith(".pending-") }
        })
    }

    @Test
    fun concurrentIdenticalCommitsPreserveFirstAndCorruptEntryIsNeverReplaced() = withLibrary { directory, library ->
        val contents = photo("png")
        val metadata = descriptor(contents)
        val second = DesktopLibrary(directory.resolve("library"), directory.resolve("cache"))
        val entered = CountDownLatch(2)
        val workers = Executors.newFixedThreadPool(2)
        try {
            val results = listOf(library, second).map { receiver ->
                workers.submit<Boolean> {
                    receiver.store(metadata) { output ->
                        entered.countDown()
                        assertTrue(entered.await(5, TimeUnit.SECONDS))
                        output.write(contents)
                    }
                }
            }.map { it.get(10, TimeUnit.SECONDS) }
            assertEquals(listOf(false, true), results.sorted())
            val original = library.list().single().file
            Files.write(original, byteArrayOf(4, 5, 6))
            assertEquals(PhotoFailure.CORRUPT, assertFailsWith<PhotoException> { library.contains(metadata) }.failure)
            assertEquals(PhotoFailure.CORRUPT, assertFailsWith<PhotoException> {
                second.store(metadata) { it.write(contents) }
            }.failure)
            assertContentEquals(byteArrayOf(4, 5, 6), Files.readAllBytes(original))
        } finally {
            workers.shutdownNow()
        }
    }

    @Test
    fun unreadableRecordsAreReportedEvenIfAllThumbnailsAreUnavailable() = withLibrary { directory, library ->
        assertEquals(LibraryListing(emptyList(), 0), library.listing())
        val original = photo("png")
        val photo = descriptor(original)
        assertTrue(library.store(photo) { it.write(original) })
        val metadata = directory.resolve("library").resolve(photo.digest).resolve("metadata.json")
        val saved = Files.readAllBytes(metadata)
        Files.writeString(metadata, "broken")
        assertEquals(LibraryListing(emptyList(), 1), library.listing())
        val next = photo("jpeg")
        assertTrue(library.store(descriptor(next)) { it.write(next) })
        assertEquals(1, library.listing().photos.size)
        assertEquals(1, library.listing().unreadable)
        Files.write(metadata, saved)
        assertEquals(0, library.listing().unreadable)
        assertEquals(2, library.listing().photos.size)
        assertTrue(library.contains(photo))
    }

    @Test
    fun unknownLibraryFormatIsPreserved() = withLibrary { directory, library ->
        val marker = directory.resolve("library").resolve(".memolight-format")
        Files.createDirectories(marker.parent)
        Files.writeString(marker, "5\n")
        assertEquals(PhotoFailure.LIBRARY, assertFailsWith<PhotoException> { library.list() }.failure)
        assertEquals("5\n", Files.readString(marker))
    }

    @Test
    fun emptyDestinationAppearingDuringTransferIsPreserved() = withLibrary { directory, library ->
        val contents = photo("png")
        val metadata = descriptor(contents)
        val destination = directory.resolve("library").resolve(metadata.digest)
        assertEquals(PhotoFailure.CORRUPT, assertFailsWith<PhotoException> {
            library.store(metadata) { output ->
                output.write(contents)
                Files.createDirectory(destination)
            }
        }.failure)
        assertTrue(Files.isDirectory(destination))
        assertEquals(0L, Files.list(destination).use { it.count() })
    }

    @Test
    fun realJpegAndHeicAreKeptByteForByte() = withLibrary { _, library ->
        val jpeg = photo("jpeg")
        // 24-pixel derivative of the project sample, encoded by Apple ImageIO.
        val heic = requireNotNull(javaClass.getResourceAsStream("/storage/lake-heic-test.heic")).use { it.readAllBytes() }
        val images = mapOf("jpg" to jpeg, "heic" to heic)
        images.values.forEach { contents ->
            assertTrue(library.store(descriptor(contents)) { it.write(contents) })
        }
        assertEquals(images.keys, library.list().map { it.file.toFile().extension }.toSet())
        library.list().forEach { record ->
            assertContentEquals(images.getValue(record.file.toFile().extension), Files.readAllBytes(record.file))
        }
    }

    @Test
    fun endingInsideJpegThumbnailCannotCompleteTheOriginal() = withLibrary { _, library ->
        val original = photo("jpeg")
        val thumbnail = photo("jpeg")
        val length = thumbnail.size + 2
        val appSegment = byteArrayOf(0xff.toByte(), 0xe1.toByte(), (length ushr 8).toByte(), length.toByte())
        val truncated = original.copyOfRange(0, 2) + appSegment + thumbnail + original.copyOfRange(2, original.size - 2)
        assertEquals(PhotoFailure.UNSUPPORTED, assertFailsWith<PhotoException> {
            library.store(descriptor(truncated)) { it.write(truncated) }
        }.failure)
        assertTrue(library.list().isEmpty())
    }

    private fun photo(format: String): ByteArray = ByteArrayOutputStream().use { output ->
        assertTrue(ImageIO.write(BufferedImage(12, 8, BufferedImage.TYPE_INT_RGB), format, output))
        output.toByteArray()
    }

    private fun descriptor(contents: ByteArray): BackupPhoto = BackupPhoto(
        HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(contents)),
        contents.size.toLong(),
        "照片",
    )

    private fun withLibrary(action: (Path, DesktopLibrary) -> Unit) {
        val directory = createTempDirectory("memolight-照片备份库-")
        try {
            action(directory, DesktopLibrary(directory.resolve("library"), directory.resolve("cache")).apply { initialize() })
        } finally {
            directory.toFile().deleteRecursively()
        }
    }
}
