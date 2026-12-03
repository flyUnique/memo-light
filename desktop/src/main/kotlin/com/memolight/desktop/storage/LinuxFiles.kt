package com.memolight.desktop.storage

import com.sun.jna.Library
import com.sun.jna.Native
import com.sun.jna.Platform
import java.io.IOException
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.Path
import java.nio.file.StandardOpenOption.READ
import java.nio.file.attribute.PosixFilePermissions

internal fun prepareDesktopDataDirectory(directory: Path) {
    if (Platform.isLinux()) LinuxFiles.createPrivateDirectory(directory)
    else Files.createDirectories(directory)
}

internal object LinuxFiles {
    val privateFilePermissions = PosixFilePermissions.asFileAttribute(PosixFilePermissions.fromString("rw-------"))
    private val privateDirectoryPermissions =
        PosixFilePermissions.asFileAttribute(PosixFilePermissions.fromString("rwx------"))
    private val libc by lazy {
        Native.load(Platform.C_LIBRARY_NAME, Libc::class.java, mapOf(Library.OPTION_STRING_ENCODING to "UTF-8"))
    }

    fun createPrivateDirectory(directory: Path) {
        Files.createDirectories(directory, privateDirectoryPermissions)
        checkPrivateDirectory(directory)
    }

    fun checkPrivateDirectory(directory: Path) = checkOwnerMode(directory, "isDirectory", OWNER_DIRECTORY_MODE)

    fun checkPrivateFile(file: Path) = checkOwnerMode(file, "isRegularFile", OWNER_FILE_MODE)

    private fun checkOwnerMode(path: Path, kind: String, mode: Int) {
        val attributes = Files.readAttributes(path, "unix:uid,mode,$kind", NOFOLLOW_LINKS)
        if (attributes[kind] != true || attributes["uid"] != libc.geteuid() ||
            (attributes["mode"] as Int and PERMISSIONS_MASK) != mode
        ) throw IOException("Unsafe local file permissions")
    }

    fun moveExclusive(source: Path, target: Path): Boolean {
        try {
            val from = source.toAbsolutePath()
            val to = target.toAbsolutePath()
            if (Path.of(from.toString()) != from || Path.of(to.toString()) != to) {
                throw IOException("Unsupported local filename")
            }
            if (libc.renameat2(AT_FDCWD, from.toString(), AT_FDCWD, to.toString(), RENAME_NOREPLACE) == 0) return true
            if (Native.getLastError() == EEXIST) return false
            throw IOException("Exclusive rename failed")
        } catch (_: LinkageError) {
            throw IOException("Exclusive rename unavailable")
        }
    }

    fun syncDirectory(path: Path) {
        FileChannel.open(path, READ, NOFOLLOW_LINKS).use { it.force(true) }
    }

    private interface Libc : Library {
        fun geteuid(): Int
        fun renameat2(oldDirectory: Int, oldPath: String, newDirectory: Int, newPath: String, flags: Int): Int
    }

    private const val AT_FDCWD = -100
    private const val RENAME_NOREPLACE = 1
    private const val EEXIST = 17
    private const val OWNER_DIRECTORY_MODE = 0b111_000_000
    private const val OWNER_FILE_MODE = 0b110_000_000
    private const val PERMISSIONS_MASK = 0b111_111_111_111
}
