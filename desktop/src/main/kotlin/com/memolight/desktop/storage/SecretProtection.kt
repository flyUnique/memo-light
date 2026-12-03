package com.memolight.desktop.storage

import com.sun.jna.Platform
import com.sun.jna.platform.win32.Crypt32Util
import com.sun.jna.platform.win32.Win32Exception
import com.sun.jna.platform.win32.WinCrypt.CRYPTPROTECT_UI_FORBIDDEN
import java.nio.file.Path
import java.security.GeneralSecurityException

/** Binds local secrets to the current user and the caller's application context. */
internal interface SecretProtection {
    fun protect(bytes: ByteArray, context: ByteArray): ByteArray
    fun unprotect(bytes: ByteArray, context: ByteArray): ByteArray
}

internal fun desktopSecretProtection(dataDirectory: Path): SecretProtection =
    if (Platform.isLinux()) LinuxSecretProtection(dataDirectory) else WindowsDpapi

internal object WindowsDpapi : SecretProtection {
    override fun protect(bytes: ByteArray, context: ByteArray): ByteArray = onWindows {
        Crypt32Util.cryptProtectData(bytes, context, CRYPTPROTECT_UI_FORBIDDEN, "Memolight", null)
    }

    override fun unprotect(bytes: ByteArray, context: ByteArray): ByteArray = onWindows {
        Crypt32Util.cryptUnprotectData(bytes, context, CRYPTPROTECT_UI_FORBIDDEN, null)
    }

    private inline fun onWindows(operation: () -> ByteArray): ByteArray {
        if (!Platform.isWindows()) throw GeneralSecurityException("Windows DPAPI unavailable")
        return try {
            operation()
        } catch (_: Win32Exception) {
            throw GeneralSecurityException("Windows DPAPI could not access the protected secret")
        } catch (_: LinkageError) {
            throw GeneralSecurityException("Windows DPAPI unavailable")
        }
    }
}
