package com.memolight.desktop.storage

import com.sun.jna.Platform
import com.sun.jna.platform.win32.Kernel32
import com.sun.jna.platform.win32.WinBase.FILE_BASIC_INFO
import com.sun.jna.platform.win32.WinBase.FILE_ID_INFO
import com.sun.jna.platform.win32.WinBase.FileBasicInfo
import com.sun.jna.platform.win32.WinBase.FileIdInfo
import com.sun.jna.platform.win32.WinBase.INVALID_HANDLE_VALUE
import com.sun.jna.platform.win32.WinDef.DWORD
import com.sun.jna.platform.win32.WinNT.FILE_FLAG_BACKUP_SEMANTICS
import com.sun.jna.platform.win32.WinNT.FILE_FLAG_OPEN_REPARSE_POINT
import com.sun.jna.platform.win32.WinNT.FILE_READ_ATTRIBUTES
import com.sun.jna.platform.win32.WinNT.FILE_SHARE_DELETE
import com.sun.jna.platform.win32.WinNT.FILE_SHARE_READ
import com.sun.jna.platform.win32.WinNT.FILE_SHARE_WRITE
import com.sun.jna.platform.win32.WinNT.OPEN_EXISTING
import java.io.IOException
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.Path
import java.nio.file.attribute.BasicFileAttributes
import java.nio.file.attribute.FileTime
import java.util.HexFormat
import java.util.concurrent.TimeUnit

/** Metadata is a first line of defense. Subsequent reads also verify the first content digest. */
internal data class FileVersion(val identity: String, val size: Long, val modified: FileTime, val changeStamp: Long)

internal fun Path.fileVersion(): FileVersion? = try {
    if (Platform.isWindows()) {
        val info = Files.readAttributes(this, BasicFileAttributes::class.java)
        if (!info.isRegularFile) null else windowsAttributes(directory = false) { id, change ->
            FileVersion(id, info.size(), info.lastModifiedTime(), change)
        }
    } else {
        val info = Files.readAttributes(this, "unix:dev,ino,size,lastModifiedTime,ctime,isRegularFile")
        if (info["isRegularFile"] != true) null else FileVersion(
            "${info["dev"]}:${info["ino"]}", info["size"] as Long,
            info["lastModifiedTime"] as FileTime, (info["ctime"] as FileTime).to(TimeUnit.NANOSECONDS),
        )
    }
} catch (_: IOException) {
    null
} catch (_: SecurityException) {
    null
}

internal fun Path.directoryId(): String {
    if (Platform.isWindows()) {
        val info = Files.readAttributes(this, BasicFileAttributes::class.java, NOFOLLOW_LINKS)
        if (!info.isDirectory || info.isOther) throw IOException("Invalid library directory")
        return windowsAttributes(directory = true) { id, _ -> id }
    }
    val info = Files.readAttributes(this, "unix:dev,ino,isDirectory,isOther", NOFOLLOW_LINKS)
    if (info["isDirectory"] != true || info["isOther"] != false) throw IOException("Invalid library directory")
    return "${info["dev"]}:${info["ino"]}"
}

private inline fun <T> Path.windowsAttributes(directory: Boolean, read: (String, Long) -> T): T {
    val native = Kernel32.INSTANCE
    val flags = if (directory) FILE_FLAG_BACKUP_SEMANTICS or FILE_FLAG_OPEN_REPARSE_POINT else 0
    val handle = native.CreateFile(
        toAbsolutePath().win32Path(), FILE_READ_ATTRIBUTES, FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE,
        null, OPEN_EXISTING, flags, null,
    )
    if (handle == null || handle == INVALID_HANDLE_VALUE) throw IOException("File attributes unavailable")
    try {
        val id = FILE_ID_INFO()
        if (!native.GetFileInformationByHandleEx(handle, FileIdInfo, id.pointer, DWORD(id.size().toLong()))) {
            throw IOException("File identifier unavailable")
        }
        id.read()
        val identifier = ByteArray(id.FileId.Identifier.size) { id.FileId.Identifier[it].toByte() }
        val identity = "${id.VolumeSerialNumber}:${HexFormat.of().formatHex(identifier)}"
        if (directory) return read(identity, 0)
        val info = FILE_BASIC_INFO()
        if (!native.GetFileInformationByHandleEx(handle, FileBasicInfo, info.pointer, DWORD(info.size().toLong()))) {
            throw IOException("File change time unavailable")
        }
        info.read()
        return read(identity, info.ChangeTime.value)
    } finally {
        native.CloseHandle(handle)
    }
}

internal fun Path.win32Path(): String {
    val path = toString()
    return if (path.startsWith("\\\\")) "\\\\?\\UNC\\${path.drop(2)}" else "\\\\?\\$path"
}
