package com.memolight.android.backup

import com.memolight.protocol.BackupPhoto
import com.memolight.protocol.PhotoException
import com.memolight.protocol.PhotoFailure
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.nio.file.attribute.PosixFilePermissions
import java.security.MessageDigest
import java.util.Base64
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class PhotoFilesTest {
    private val bytes = byteArrayOf(12, 34, 56)
    private val hash = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
    private val descriptor = BackupPhoto(hash, bytes.size.toLong(), "原件.jpg")

    @Test
    fun pngValidationBlocksPublicationAndPreservesMalformedExistingCopies() = withLibrary { _, root ->
        // Exercise the format check that follows BitmapFactory's platform-specific bounds check.
        val files = PhotoFiles(root, checkNotNull(root.parentFile)) { file ->
            PhotoFormat.checkPng(file)
            PhotoFormat.PNG
        }
        val png = Base64.getDecoder().decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAC0lEQVR4nGNgAAIAAAUAAXpeqz8AAAAASUVORK5CYII=")
        val item = descriptorFor(png, "valid.png")
        assertTrue(files.store(item) { it.write(png) })
        assertTrue(files.contains(item))
        val repeated = png + png.copyOfRange(png.size - 12, png.size)
        val badCrc = png.clone().apply { this[51] = 0 }
        for (bad in listOf(repeated, png + "extra".toByteArray(), badCrc)) {
            assertEquals(PhotoFailure.UNSUPPORTED, assertFailsWith<PhotoException> {
                files.store(descriptorFor(bad, "bad.png")) { it.write(bad) }
            }.failure)
        }
        assertEquals(listOf(item.digest), root.list().orEmpty().toList())

        val legacy = descriptorFor(repeated, "old.png")
        val entry = root.resolve(legacy.digest).apply { check(mkdir()) }
        val original = entry.resolve("photo.png").apply { writeBytes(repeated) }
        assertEquals(PhotoFailure.CORRUPT, assertFailsWith<PhotoException> { files.contains(legacy) }.failure)
        assertContentEquals(repeated, original.readBytes())
    }

    @Test
    fun commitsOnceAndVerifiesThePublishedOriginalOnReplay() = withLibrary { files, _ ->
        assertFalse(files.contains(descriptor))
        assertTrue(files.store(descriptor) { it.write(bytes) })
        val renamed = descriptor.copy(displayName = "重新命名.jpg")
        assertTrue(files.contains(renamed))
        assertFalse(files.store(renamed) { it.write(bytes) })
        val record = files.list().photos.single()
        assertEquals(descriptor.displayName, record.name)
        assertContentEquals(bytes, record.file.readBytes())
        record.file.writeBytes(byteArrayOf(12, 0, 56))
        assertEquals(PhotoFailure.CORRUPT, assertFailsWith<PhotoException> { files.contains(descriptor) }.failure)
    }

    @Test
    fun failedIntegrityAndInterruptedBodyLeaveNoPublishedEntry() = withLibrary { files, library ->
        val failure = assertFailsWith<PhotoException> { files.store(descriptor) { it.write(0) } }
        assertEquals(PhotoFailure.INTEGRITY, failure.failure)
        val disconnect = IOException("fixture disconnected")
        assertTrue(assertFailsWith<IOException> { files.store(descriptor) { throw disconnect } } === disconnect)
        assertTrue(files.list().photos.isEmpty())
        assertTrue(library.listFiles().orEmpty().isEmpty())
    }

    @Test
    fun startupSweepRemovesOnlyOldRecognizedStagesAndNeverFollowsSymlinks() = withLibrary { files, library ->
        val cache = checkNotNull(library.parentFile)
        val now = System.currentTimeMillis()
        val old = now - 48 * 60 * 60 * 1000L
        val oldSend = cache.resolve("original-123.part").apply {
            writeBytes(bytes)
            check(setLastModified(old))
        }
        val freshSend = cache.resolve("original-456.part").apply { writeBytes(bytes) }
        val committed = library.resolve(hash).apply {
            check(mkdirs())
            resolve("photo.jpg").writeBytes(bytes)
        }
        val freshStage = library.resolve(".pending-456").apply { check(mkdir()) }
        val oldStage = library.resolve(".pending-123").apply {
            check(mkdir())
            Files.createSymbolicLink(resolve("link").toPath(), committed.toPath())
            check(setLastModified(old))
        }
        val unknown = library.resolve(".pending-manual").apply {
            check(mkdir())
            check(setLastModified(old))
        }

        files.reclaimIdleStaging(now)

        assertFalse(oldSend.exists())
        assertFalse(oldStage.exists())
        assertTrue(freshSend.exists())
        assertTrue(freshStage.exists())
        assertTrue(unknown.exists())
        assertContentEquals(bytes, committed.resolve("photo.jpg").readBytes())
    }

    @Test
    fun reusesDisplayInventoryUntilAnotherReceiverPublishesAnOriginal() = withLibrary { files, library ->
        assertTrue(files.list().photos.isEmpty())
        assertTrue(files.store(descriptor) { it.write(bytes) })
        val published = files.list().photos.single()
        library.resolve(hash).resolve("name").writeText("更改的展示名.jpg")
        assertEquals(descriptor.displayName, files.list().photos.single().name)

        val other = PhotoFiles(library, library.parentFile ?: error("expected a library parent")) { PhotoFormat.JPEG }
        val extra = descriptorFor(byteArrayOf(0), "另一张.jpg")
        assertTrue(other.store(extra) { it.write(0) })
        assertEquals(setOf(extra.displayName, "更改的展示名.jpg"), files.list().photos.map { it.name }.toSet())

        published.file.writeBytes(byteArrayOf(12, 0, 56))
        assertEquals(PhotoFailure.CORRUPT, assertFailsWith<PhotoException> { files.contains(descriptor) }.failure)
    }

    @Test
    fun retriesAnInventoryReadAfterTheLibraryBecomesReadable() = withLibrary { files, library ->
        library.writeText("fixture: the directory is unavailable")
        assertFailsWith<IOException> { files.list() }
        assertTrue(library.delete())
        assertTrue(files.store(descriptor) { it.write(bytes) })
        assertEquals(descriptor.displayName, files.list().photos.single().name)
    }

    @Test
    fun anUnreadableDisplayNameDoesNotHideOtherBackups() = withLibrary { files, library ->
        val extra = descriptorFor(byteArrayOf(0), "另一张.jpg")
        assertTrue(files.store(descriptor) { it.write(bytes) })
        assertTrue(files.store(extra) { it.write(0) })
        val name = library.resolve(hash).resolve("name").toPath()
        if (!Files.getFileStore(name).supportsFileAttributeView("posix")) return@withLibrary
        val original = Files.getPosixFilePermissions(name)
        try {
            Files.setPosixFilePermissions(name, PosixFilePermissions.fromString("---------"))
            if (!Files.isReadable(name)) assertEquals(extra.displayName, files.list().photos.single().name)
        } finally {
            Files.setPosixFilePermissions(name, original)
        }
    }

    @Test
    fun reportsUnreadableRecordsAndBypassesCacheOnExplicitRetry() = withLibrary { files, library ->
        assertEquals(LibraryInventory(emptyList(), 0), files.list())
        assertTrue(files.store(descriptor) { it.write(bytes) })
        val metadata = library.resolve(hash).resolve("name")
        metadata.writeBytes(byteArrayOf(0x80.toByte()))
        assertEquals(LibraryInventory(emptyList(), 1), files.list())
        assertTrue(files.contains(descriptor))
        val extra = descriptorFor(byteArrayOf(0), "另一张.jpg")
        assertTrue(files.store(extra) { it.write(0) })
        val partial = files.list()
        assertEquals(1, partial.unreadable)
        assertEquals(extra.displayName, partial.photos.single().name)
        metadata.writeText(descriptor.displayName)
        assertEquals(partial, files.list())
        val repaired = files.list(force = true)
        assertEquals(2, repaired.photos.size)
        assertEquals(0, repaired.unreadable)
        assertEquals(repaired, files.list())
        assertTrue(files.contains(descriptor))
    }

    private fun descriptorFor(bytes: ByteArray, name: String) = BackupPhoto(
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) },
        bytes.size.toLong(),
        name,
    )

    private fun withLibrary(test: (PhotoFiles, File) -> Unit) {
        val base = Files.createTempDirectory("memolight-library").toFile()
        try {
            val root = base.resolve("library")
            // Keep format detection separate. These tests exercise the same file commit used on Android.
            test(PhotoFiles(root, base) { PhotoFormat.JPEG }, root)
        } finally {
            base.deleteRecursively()
        }
    }
}
