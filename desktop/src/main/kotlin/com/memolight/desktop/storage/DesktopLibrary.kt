package com.memolight.desktop.storage

import com.memolight.protocol.BackupLibrary
import com.memolight.protocol.BackupPhoto
import com.memolight.protocol.PHOTO_CHUNK_SIZE
import com.memolight.protocol.PhotoException
import com.memolight.protocol.PhotoFailure
import com.memolight.protocol.PreparedPhoto
import com.sun.jna.Platform
import com.sun.jna.platform.win32.Kernel32
import com.sun.jna.platform.win32.WinBase.FILE_ID_INFO
import com.sun.jna.platform.win32.WinBase.FileIdInfo
import com.sun.jna.platform.win32.WinBase.INVALID_HANDLE_VALUE
import com.sun.jna.platform.win32.WinBase.MOVEFILE_WRITE_THROUGH
import com.sun.jna.platform.win32.WinDef.DWORD
import com.sun.jna.platform.win32.WinNT.FILE_FLAG_BACKUP_SEMANTICS
import com.sun.jna.platform.win32.WinNT.FILE_FLAG_OPEN_REPARSE_POINT
import com.sun.jna.platform.win32.WinNT.FILE_READ_ATTRIBUTES
import com.sun.jna.platform.win32.WinNT.FILE_SHARE_DELETE
import com.sun.jna.platform.win32.WinNT.FILE_SHARE_READ
import com.sun.jna.platform.win32.WinNT.FILE_SHARE_WRITE
import com.sun.jna.platform.win32.WinNT.OPEN_EXISTING
import java.io.FileOutputStream
import java.io.IOException
import java.io.OutputStream
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.Path
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.nio.file.StandardOpenOption.CREATE
import java.nio.file.StandardOpenOption.WRITE
import java.nio.file.attribute.BasicFileAttributes
import java.security.DigestOutputStream
import java.security.MessageDigest
import java.util.HexFormat
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.longOrNull

internal data class LibraryPhoto(val name: String, val file: Path, val byteCount: Long)

/** The backing root is the selected Memolight directory. Run all methods on an I/O dispatcher. */
internal class DesktopLibrary(root: Path, cache: Path) : BackupLibrary {
    private data class Record(val photo: BackupPhoto, val file: Path, val format: DesktopPhotoFormat)
    private class InterruptedBody(val failure: IOException) : IOException()
    private val root = root.toAbsolutePath().normalize()
    private val cache = cache.toAbsolutePath().normalize()

    fun validate() {
        prepareLibrary()
    }

    fun prepare(source: Path, checkActive: () -> Unit): PreparedPhoto {
        val snapshot = storage {
            prepareDesktopDataDirectory(cache)
            Files.createTempFile(cache, "original-", ".part")
        }
        var handedOff = false
        try {
            val digest = sha256()
            val length = Files.newInputStream(source).use { input ->
                DigestOutputStream(Files.newOutputStream(snapshot), digest).use { target ->
                    val buffer = ByteArray(PHOTO_CHUNK_SIZE)
                    var count = 0L
                    while (true) {
                        checkActive()
                        val read = input.read(buffer)
                        if (read < 0) break
                        if (read == 0) throw PhotoException(PhotoFailure.SOURCE)
                        target.write(buffer, 0, read)
                        count += read
                    }
                    count
                }
            }
            if (length == 0L) throw PhotoException(PhotoFailure.SOURCE)
            val name = source.fileName?.toString()?.takeIf { it.isNotEmpty() && it.encodeToByteArray().size <= 1024 } ?: "照片"
            return PreparedPhoto(BackupPhoto(digest.hex(), length, name), snapshot.toFile()).also { handedOff = true }
        } catch (failure: PhotoException) {
            throw failure
        } catch (_: IOException) {
            throw PhotoException(PhotoFailure.SOURCE)
        } catch (_: SecurityException) {
            throw PhotoException(PhotoFailure.SOURCE)
        } finally {
            if (!handedOff) runCatching { Files.deleteIfExists(snapshot) }
        }
    }

    override fun contains(photo: BackupPhoto): Boolean {
        prepareLibrary()
        return containsVerified(photo)
    }

    override fun store(photo: BackupPhoto, body: (OutputStream) -> Unit): Boolean {
        val rootKey = prepareLibrary()
        val stage = storage { Files.createTempDirectory(root, ".pending-") }
        var published = false
        try {
            val raw = stage.resolve("payload")
            val hash = sha256()
            FileOutputStream(raw.toFile()).use { file ->
                val digest = DigestOutputStream(file, hash)
                try {
                    body(digest)
                } catch (failure: PhotoException) {
                    throw failure
                } catch (failure: IOException) {
                    // A read failure must escape the session because its frame boundary may be lost.
                    throw InterruptedBody(failure)
                }
                digest.flush()
                file.fd.sync()
            }
            if (Files.size(raw) != photo.byteCount || hash.hex() != photo.digest) {
                throw PhotoException(PhotoFailure.INTEGRITY)
            }
            val format = DesktopPhotoFormat.identify(raw)
            Files.move(raw, stage.resolve("photo.${format.extension}"))
            val metadata = JsonObject(
                mapOf(
                    "photo" to JsonObject(mapOf(
                        "digest" to JsonPrimitive(photo.digest),
                        "displayName" to JsonPrimitive(photo.displayName),
                        "byteCount" to JsonPrimitive(photo.byteCount),
                    )),
                    "fileExtension" to JsonPrimitive(format.extension),
                ),
            )
            writeSynced(stage.resolve(METADATA), metadata.toString().encodeToByteArray())
            if (Platform.isLinux()) LinuxFiles.syncDirectory(stage)

            checkLibraryIdentity(rootKey)
            published = publish(stage, root.resolve(photo.digest))
            if (published) return true
            if (!containsVerified(photo)) throw PhotoException(PhotoFailure.STORAGE)
            return false
        } catch (failure: PhotoException) {
            throw failure
        } catch (failure: InterruptedBody) {
            throw failure.failure
        } catch (_: IOException) {
            throw PhotoException(PhotoFailure.STORAGE)
        } catch (_: SecurityException) {
            throw PhotoException(PhotoFailure.STORAGE)
        } finally {
            if (!published && runCatching { libraryIdentity() == rootKey }.getOrDefault(false)) removeStage(stage)
        }
    }

    fun list(): List<LibraryPhoto> {
        prepareLibrary()
        return storage {
            Files.newDirectoryStream(root).use { entries ->
                entries.asSequence()
                    .map { it.fileName.toString() }
                    .filter(DIGEST_NAME::matches)
                    .mapNotNull { digest ->
                        try {
                            readRecord(digest).let { LibraryPhoto(it.photo.displayName, it.file, it.photo.byteCount) }
                        } catch (_: PhotoException) {
                            null
                        }
                    }
                    .sortedWith(compareBy(LibraryPhoto::name, { it.file.parent.fileName.toString() }))
                    .toList()
            }
        }
    }

    private fun containsVerified(photo: BackupPhoto): Boolean {
        val entryPath = root.resolve(photo.digest)
        if (Files.notExists(entryPath, NOFOLLOW_LINKS)) return false
        val record = readRecord(photo.digest)
        return try {
            if (record.photo.byteCount != photo.byteCount || hash(record.file) != photo.digest ||
                DesktopPhotoFormat.identify(record.file) != record.format
            ) corrupt()
            true
        } catch (_: IOException) {
            corrupt()
        } catch (_: SecurityException) {
            corrupt()
        }
    }

    private fun readRecord(digest: String): Record {
        val entry = root.resolve(digest)
        val metadata = entry.resolve(METADATA)
        return try {
            if (!directoryAttributes(entry).let { it.isDirectory && !it.isOther } ||
                !Files.isRegularFile(metadata, NOFOLLOW_LINKS)
            ) corrupt()
            val contents = Files.newInputStream(metadata, NOFOLLOW_LINKS).use { it.readNBytes(METADATA_LIMIT + 1) }
            if (contents.size > METADATA_LIMIT) corrupt()
            val objectValue = Json.parseToJsonElement(contents.decodeToString(throwOnInvalidSequence = true)) as? JsonObject ?: corrupt()
            val photo = objectValue["photo"] as? JsonObject ?: corrupt()
            val format = DesktopPhotoFormat.entries.firstOrNull { it.extension == objectValue.string("fileExtension") } ?: corrupt()
            val name = photo.string("displayName")
            val byteCount = (photo["byteCount"] as? JsonPrimitive)?.takeUnless(JsonPrimitive::isString)?.longOrNull ?: corrupt()
            val descriptor = BackupPhoto(photo.string("digest"), byteCount, name)
            val file = entry.resolve("photo.${format.extension}")
            if (descriptor.digest != digest || !Files.isRegularFile(file, NOFOLLOW_LINKS) || Files.size(file) != byteCount) corrupt()
            Record(descriptor, file, format)
        } catch (_: IOException) {
            corrupt()
        } catch (_: SecurityException) {
            corrupt()
        } catch (_: IllegalArgumentException) {
            corrupt()
        }
    }

    private fun JsonObject.string(key: String): String =
        (get(key) as? JsonPrimitive)?.takeIf(JsonPrimitive::isString)?.content ?: corrupt()

    private fun prepareLibrary(): Any? = storage {
        Files.createDirectories(root)
        val key = libraryIdentity()
        val marker = root.resolve(".memolight-format")
        if (Files.notExists(marker, NOFOLLOW_LINKS)) {
            val staged = Files.createTempFile(root, ".pending-format-", ".tmp")
            try {
                writeSynced(staged, FORMAT)
                checkLibraryIdentity(key)
                publish(staged, marker)
            } finally {
                if (runCatching { libraryIdentity() == key }.getOrDefault(false)) {
                    runCatching { Files.deleteIfExists(staged) }
                }
            }
        }
        if (!Files.isRegularFile(marker, NOFOLLOW_LINKS)) throw PhotoException(PhotoFailure.LIBRARY)
        val version = Files.newInputStream(marker, NOFOLLOW_LINKS).use { it.readNBytes(FORMAT.size + 1) }
        if (!FORMAT.contentEquals(version)) throw PhotoException(PhotoFailure.LIBRARY)
        checkLibraryIdentity(key)
        key
    }

    private fun directoryAttributes(directory: Path): BasicFileAttributes =
        Files.readAttributes(directory, BasicFileAttributes::class.java, NOFOLLOW_LINKS)

    private fun libraryIdentity(): Any? {
        val attributes = directoryAttributes(root)
        if (!attributes.isDirectory || attributes.isOther) throw PhotoException(PhotoFailure.STORAGE)
        if (Platform.isWindows()) {
            val native = Kernel32.INSTANCE
            val handle = native.CreateFile(
                root.win32Path(), FILE_READ_ATTRIBUTES, FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE,
                null, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS or FILE_FLAG_OPEN_REPARSE_POINT, null,
            )
            if (handle == null || handle == INVALID_HANDLE_VALUE) throw PhotoException(PhotoFailure.STORAGE)
            try {
                val id = FILE_ID_INFO()
                if (!native.GetFileInformationByHandleEx(handle, FileIdInfo, id.pointer, DWORD(id.size().toLong()))) {
                    throw PhotoException(PhotoFailure.STORAGE)
                }
                id.read()
                return id.VolumeSerialNumber to id.FileId.Identifier.map { it.toInt() }
            } finally {
                native.CloseHandle(handle)
            }
        }
        return attributes.fileKey()
    }

    private fun checkLibraryIdentity(expected: Any?) {
        if (libraryIdentity() != expected) throw PhotoException(PhotoFailure.STORAGE)
    }

    private fun publish(source: Path, destination: Path): Boolean {
        if (Platform.isWindows()) {
            if (Kernel32.INSTANCE.MoveFileEx(source.win32Path(), destination.win32Path(), DWORD(MOVEFILE_WRITE_THROUGH.toLong()))) return true
            if (Files.exists(destination, NOFOLLOW_LINKS)) return false
            throw IOException("Exclusive rename failed")
        }

        if (Platform.isLinux()) {
            val published = LinuxFiles.moveExclusive(source, destination)
            if (published) LinuxFiles.syncDirectory(root)
            return published
        }

        // The local desktop development run uses an advisory lock across JVM processes.
        return synchronized(LOCAL_PUBLISH_LOCK) {
            FileChannel.open(root.resolve(".memolight-publish.lock"), CREATE, WRITE, NOFOLLOW_LINKS).use { file ->
                file.lock().use {
                    if (Files.exists(destination, NOFOLLOW_LINKS)) false
                    else {
                        Files.move(source, destination, ATOMIC_MOVE)
                        true
                    }
                }
            }
        }
    }

    private fun Path.win32Path(): String {
        val path = toString()
        return if (path.startsWith("\\\\")) "\\\\?\\UNC\\${path.drop(2)}" else "\\\\?\\$path"
    }

    private fun removeStage(stage: Path) {
        if (!Files.isDirectory(stage, NOFOLLOW_LINKS)) return
        for (name in listOf("payload", METADATA) + DesktopPhotoFormat.entries.map { "photo.${it.extension}" }) {
            runCatching { Files.deleteIfExists(stage.resolve(name)) }
        }
        runCatching { Files.deleteIfExists(stage) }
    }

    private fun hash(photo: Path): String {
        val digest = sha256()
        Files.newInputStream(photo, NOFOLLOW_LINKS).use { input ->
            val bytes = ByteArray(PHOTO_CHUNK_SIZE)
            while (true) {
                val count = input.read(bytes)
                if (count < 0) break
                if (count == 0) throw IOException("Unexpected empty read")
                digest.update(bytes, 0, count)
            }
        }
        return digest.hex()
    }

    private fun writeSynced(path: Path, bytes: ByteArray) {
        FileOutputStream(path.toFile()).use {
            it.write(bytes)
            it.fd.sync()
        }
    }

    private inline fun <T> storage(action: () -> T): T = try {
        action()
    } catch (failure: PhotoException) {
        throw failure
    } catch (_: IOException) {
        throw PhotoException(PhotoFailure.STORAGE)
    } catch (_: SecurityException) {
        throw PhotoException(PhotoFailure.STORAGE)
    }

    private fun corrupt(): Nothing = throw PhotoException(PhotoFailure.CORRUPT)
    private fun sha256(): MessageDigest = MessageDigest.getInstance("SHA-256")
    private fun MessageDigest.hex(): String = HexFormat.of().formatHex(digest())

    private companion object {
        const val METADATA = "metadata.json"
        const val METADATA_LIMIT = 16 * 1024
        val DIGEST_NAME = Regex("[0-9a-f]{64}")
        val FORMAT = "1\n".encodeToByteArray()
        val LOCAL_PUBLISH_LOCK = Any()
    }
}
