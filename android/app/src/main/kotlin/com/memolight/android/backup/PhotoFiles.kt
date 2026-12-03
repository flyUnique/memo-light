package com.memolight.android.backup

import android.content.ContentResolver
import android.net.Uri
import android.provider.OpenableColumns
import com.memolight.protocol.BackupLibrary
import com.memolight.protocol.BackupPhoto
import com.memolight.protocol.PHOTO_CHUNK_SIZE
import com.memolight.protocol.PhotoException
import com.memolight.protocol.PhotoFailure
import com.memolight.protocol.PreparedPhoto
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

internal class PhotoFiles(
    private val root: File,
    private val cache: File,
    private val identify: (File) -> PhotoFormat = PhotoFormat::identify,
) : BackupLibrary {
    private class InterruptedBody(val failure: IOException) : IOException()

    val libraryChanges = LIBRARY_CHANGES.asStateFlow()
    private var inventory: Pair<Long, List<LibraryPhoto>>? = null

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

    fun prepare(resolver: ContentResolver, uri: Uri, checkActive: () -> Unit): PreparedPhoto {
        reclaimIdleStaging()
        val snapshot = try { File.createTempFile("original-", ".part", cache) }
        catch (_: IOException) { throw PhotoException(PhotoFailure.STORAGE) }
        var handedOff = false
        try {
            val name = nameOf(resolver, uri)
            val hash = MessageDigest.getInstance("SHA-256")
            val source = resolver.openInputStream(uri) ?: throw PhotoException(PhotoFailure.SOURCE)
            val length = source.use { input ->
                DigestOutputStream(snapshot.outputStream(), hash).use { out ->
                    val bytes = ByteArray(PHOTO_CHUNK_SIZE)
                    var count = 0L
                    while (true) {
                        checkActive()
                        val read = input.read(bytes)
                        if (read < 0) break
                        if (read == 0) throw PhotoException(PhotoFailure.SOURCE)
                        out.write(bytes, 0, read)
                        count += read
                    }
                    count
                }
            }
            if (length <= 0) throw PhotoException(PhotoFailure.SOURCE)
            return PreparedPhoto(BackupPhoto(hash.digest().hex(), length, name), snapshot).also { handedOff = true }
        } catch (error: PhotoException) {
            throw error
        } catch (_: IOException) {
            throw PhotoException(PhotoFailure.SOURCE)
        } catch (_: SecurityException) {
            throw PhotoException(PhotoFailure.SOURCE)
        } finally {
            if (!handedOff) snapshot.delete()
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
    fun list(): List<LibraryPhoto> {
        val revision = libraryChanges.value
        inventory?.takeIf { it.first == revision }?.let { return it.second }
        return readInventory().also { inventory = revision to it }
    }

    private fun readInventory(): List<LibraryPhoto> {
        val entries = root.listFiles() ?: if (Files.notExists(root.toPath())) return emptyList() else throw IOException()
        return entries.asSequence()
            .filter { it.name.length == 64 && it.name.all { c -> c in '0'..'9' || c in 'a'..'f' } }
            .mapNotNull { entry ->
                val photo = photoFile(entry) ?: return@mapNotNull null
                val name = entry.resolve("name")
                if (!name.isFile || name.length() !in 1..1024) return@mapNotNull null
                try { LibraryPhoto(name.readText(), photo, photo.length()) } catch (_: IOException) { null }
            }.sortedBy { it.name }.toList()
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

    private fun nameOf(resolver: ContentResolver, uri: Uri): String =
        resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
            if (it.moveToFirst()) it.getString(0) else null
        }?.takeIf { it.isNotEmpty() && it.encodeToByteArray().size <= 1024 } ?: "照片"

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
