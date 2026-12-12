package com.memolight.android.backup

import com.memolight.protocol.BackupLibrary
import com.memolight.protocol.BackupPhoto
import com.memolight.protocol.PHOTO_CHUNK_SIZE
import com.memolight.protocol.PhotoException
import com.memolight.protocol.PhotoFailure
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.OutputStream
import java.io.UncheckedIOException
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.security.DigestOutputStream
import java.security.MessageDigest
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow

internal data class LibraryPhoto(val name: String, val file: File, val byteCount: Long)

internal data class LibraryInventory(val photos: List<LibraryPhoto>, val unreadable: Int)

internal class PhotoFiles(
    private val root: File,
    private val cache: File,
    private val identify: (File) -> PhotoFormat = PhotoFormat::identify,
) : BackupLibrary {
    private class InterruptedBody(val failure: IOException) : IOException()

    val libraryChanges = LIBRARY_CHANGES.asStateFlow()
    private var inventory: Pair<Long, LibraryInventory>? = null

    fun reclaimIdleStaging(now: Long = System.currentTimeMillis()) = synchronized(SWEPT_LIBRARIES) {
        // Every writer in this process passes through this sweep before creating its first stage.
        // A fresh stage may be left by a recently interrupted process. Give it the full grace period.
        if (!SWEPT_LIBRARIES.add(root.absolutePath)) return@synchronized
        val cutoff = now - STAGING_GRACE_MILLIS
        cache.listFiles().orEmpty().filter { ORIGINAL_STAGE.matches(it.name) }.forEach { entry ->
            if (Files.isRegularFile(entry.toPath(), NOFOLLOW_LINKS) && entry.lastModified() in 1..cutoff) entry.delete()
        }
        root.listFiles().orEmpty().filter { RECEIVE_STAGE.matches(it.name) }.forEach { entry ->
            if (Files.isDirectory(entry.toPath(), NOFOLLOW_LINKS) && entry.lastModified() in 1..cutoff) {
                try {
                    Files.walk(entry.toPath()).use { paths ->
                        paths.sorted(Comparator.reverseOrder()).forEach { Files.deleteIfExists(it) }
                    }
                } catch (_: IOException) {
                    // A leftover stage is invisible to the inventory and can be reclaimed on a later launch.
                } catch (_: UncheckedIOException) {
                }
            }
        }
    }

    override fun contains(photo: BackupPhoto): Boolean {
        val stored = root.resolve(photo.digest)
        if (!stored.exists()) return false
        return try {
            val file = photoFile(stored) ?: throw PhotoException(PhotoFailure.CORRUPT)
            if (file.length() != photo.byteCount || hashOf(file) != photo.digest ||
                identify(file).extension != file.extension) {
                throw PhotoException(PhotoFailure.CORRUPT)
            }
            true
        } catch (_: IOException) {
            throw PhotoException(PhotoFailure.CORRUPT)
        }
    }

    override fun store(photo: BackupPhoto, body: (OutputStream) -> Unit): Boolean {
        reclaimIdleStaging()
        val stage = try {
            Files.createDirectories(root.toPath())
            Files.createTempDirectory(root.toPath(), ".pending-").toFile()
        } catch (_: IOException) {
            throw PhotoException(PhotoFailure.STORAGE)
        }
        try {
            val raw = stage.resolve("payload")
            val hash = MessageDigest.getInstance("SHA-256")
            FileOutputStream(raw).use { file ->
                val digest = DigestOutputStream(file, hash)
                try { body(digest) }
                catch (error: PhotoException) { throw error }
                catch (error: IOException) { throw InterruptedBody(error) }
                digest.flush()
                file.fd.sync()
            }
            if (raw.length() != photo.byteCount || hash.digest().hex() != photo.digest) {
                throw PhotoException(PhotoFailure.INTEGRITY)
            }
            val extension = identify(raw).extension
            Files.move(raw.toPath(), stage.resolve("photo.$extension").toPath())
            FileOutputStream(stage.resolve("name")).use {
                it.write(photo.displayName.encodeToByteArray())
                it.fd.sync()
            }
            return synchronized(PUBLISH_LOCK) {
                if (contains(photo)) false
                else {
                    Files.move(stage.toPath(), root.resolve(photo.digest).toPath(), ATOMIC_MOVE)
                    LIBRARY_CHANGES.value += 1
                    true
                }
            }
        } catch (error: PhotoException) {
            throw error
        } catch (error: IOException) {
            // A body read failure must terminate the connection because its frame boundary may be lost.
            if (error is InterruptedBody) throw error.failure
            throw PhotoException(PhotoFailure.STORAGE)
        } finally {
            stage.deleteRecursively()
        }
    }

    @Synchronized
    fun list(force: Boolean = false, checkActive: () -> Unit = {}): LibraryInventory {
        checkActive()
        val revision = libraryChanges.value
        if (!force) inventory?.takeIf { it.first == revision }?.let { return it.second }
        return readInventory(checkActive).also { checkActive(); inventory = revision to it }
    }

    private fun readInventory(checkActive: () -> Unit): LibraryInventory {
        val entries = root.listFiles()
            ?: if (Files.notExists(root.toPath())) return LibraryInventory(emptyList(), 0) else throw IOException()
        val records = mutableListOf<LibraryPhoto>()
        var unreadable = 0
        for (entry in entries) {
            checkActive()
            if (entry.name.length != 64 || !entry.name.all { it in '0'..'9' || it in 'a'..'f' }) continue
            val record = try {
                val photo = photoFile(entry)
                val name = entry.resolve("name")
                if (photo == null || photo.length() <= 0 || !photo.canRead() || !name.isFile || name.length() !in 1..1024) null
                else LibraryPhoto(name.readBytes().decodeToString(throwOnInvalidSequence = true), photo, photo.length())
            } catch (_: IOException) {
                null
            } catch (_: SecurityException) {
                null
            }
            if (record == null) unreadable++ else records.add(record)
        }
        checkActive()
        records.sortBy { it.name }
        return LibraryInventory(records, unreadable)
    }

    private fun photoFile(entry: File): File? = PhotoFormat.entries.map { entry.resolve("photo.${it.extension}") }
        .singleOrNull { it.isFile }

    private fun hashOf(file: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val bytes = ByteArray(PHOTO_CHUNK_SIZE)
            while (true) {
                val read = input.read(bytes)
                if (read < 0) break
                if (read == 0) throw IOException()
                digest.update(bytes, 0, read)
            }
        }
        return digest.digest().hex()
    }

    private fun ByteArray.hex(): String = joinToString("") { "%02x".format(it.toInt() and 0xff) }

    private companion object {
        // All workspaces in this Android process share the private destination.
        val PUBLISH_LOCK = Any()
        val LIBRARY_CHANGES = MutableStateFlow(0L)
        val SWEPT_LIBRARIES = mutableSetOf<String>()
        val ORIGINAL_STAGE = Regex("original-[0-9]+\\.part")
        val RECEIVE_STAGE = Regex("\\.pending-[0-9]+")
        const val STAGING_GRACE_MILLIS = 24 * 60 * 60 * 1000L
    }
}
