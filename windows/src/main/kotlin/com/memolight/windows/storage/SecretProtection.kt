package com.memolight.windows.storage

import com.sun.jna.Platform
import com.sun.jna.platform.win32.Crypt32Util
import com.sun.jna.platform.win32.Win32Exception
import com.sun.jna.platform.win32.WinCrypt.CRYPTPROTECT_UI_FORBIDDEN
import java.security.GeneralSecurityException

/** Binds secrets to the current Windows user and the caller's application context. */
internal interface SecretProtection {
    fun protect(bytes: ByteArray, context: ByteArray): ByteArray
    fun unprotect(bytes: ByteArray, context: ByteArray): ByteArray
}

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
