package com.memolight.android.pairing

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import com.memolight.protocol.LanInvitation
import com.memolight.protocol.PairingChannel
import com.memolight.protocol.PairingException
import java.io.IOException
import java.security.KeyStore
import java.security.KeyStoreException
import java.util.Base64
import java.util.Locale
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal data class PairingHostSettings(
    val tailnetAddress: String = "",
    val relayHost: String = "",
    val relayPort: Int = 443,
    val relayKeySaved: Boolean = false,
) {
    fun hasRelayKey(host: String, port: Int?): Boolean =
        relayKeySaved && relayHost.equals(host.trim(), ignoreCase = true) && relayPort == port

    fun request(channel: PairingChannel): HostRequest? = when (channel) {
        PairingChannel.LAN, PairingChannel.BLUETOOTH -> HostRequest(channel)
        PairingChannel.TAILSCALE -> tailnetAddress.takeIf(String::isNotBlank)?.let {
            HostRequest(channel, tailnetAddress = it)
        }
        PairingChannel.RELAY -> if (relayHost.isNotBlank() && relayKeySaved) {
            HostRequest(channel, relayHost = relayHost, relayPort = relayPort)
        } else null
    }
}

internal data class TailnetSettingsDraft(val address: String = "", val saving: Boolean = false, val message: String? = null) {
    val valid: Boolean get() = address.isBlank() || try {
        LanInvitation.tailnetAddress(address)
        true
    } catch (_: PairingException) {
        false
    }
}

internal data class RelaySettingsDraft(
    val host: String = "",
    val port: String = "443",
    val accessKey: String = "",
    val saving: Boolean = false,
    val message: String? = null,
) {
    val portNumber: Int? get() = port.toIntOrNull()?.takeIf { it in 1..65535 && port.all { digit -> digit in '0'..'9' } }
    val normalizedHost: String? get() = try { LanInvitation.relayHost(host) } catch (_: PairingException) { null }
    val keyValid: Boolean get() = AndroidInvitationHost.RELAY_KEY.matches(accessKey)

    // Preserve older bindings whose host used brackets or a trailing dot.
    fun hasSavedKey(saved: PairingHostSettings): Boolean =
        saved.hasRelayKey(host, portNumber) || normalizedHost?.let { saved.hasRelayKey(it, portNumber) } == true
}

/** Keeps the relay credential encrypted under a separate app-owned key. */
internal class PairingHostSettingsStore(context: Context) {
    private val storage = context.getSharedPreferences("pairing-host-settings", Context.MODE_PRIVATE)

    fun load() = PairingHostSettings(
        tailnetAddress = storage.getString("tailnet-address", "").orEmpty(),
        relayHost = storage.getString("relay-host", "").orEmpty(),
        relayPort = storage.getInt("relay-port", 443),
        relayKeySaved = storage.contains("relay-credential"),
    )

    fun saveTailnet(address: String) {
        if (!storage.edit().putString("tailnet-address", address).commit()) throw IOException()
    }

    fun relayCredential(host: String, port: Int): String? {
        if (!load().hasRelayKey(host, port)) return null
        val encoded = storage.getString("relay-credential", null) ?: return null
        val bytes = try { Base64.getDecoder().decode(encoded) } catch (_: IllegalArgumentException) { throw IOException() }
        if (bytes.size <= IV_LENGTH) throw IOException()
        val cipher = Cipher.getInstance(CIPHER)
        val key = encryptionKey(create = false)
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, bytes, 0, IV_LENGTH))
        cipher.updateAAD(endpoint(host, port))
        return cipher.doFinal(bytes, IV_LENGTH, bytes.size - IV_LENGTH).decodeToString()
    }

    fun saveRelay(host: String, port: Int, accessKey: String) {
        val cipher = Cipher.getInstance(CIPHER)
        cipher.init(Cipher.ENCRYPT_MODE, encryptionKey(create = true))
        cipher.updateAAD(endpoint(host, port))
        val encrypted = Base64.getEncoder().encodeToString(cipher.iv + cipher.doFinal(accessKey.encodeToByteArray()))
        if (!storage.edit().putString("relay-host", host).putInt("relay-port", port)
                .putString("relay-credential", encrypted).commit()
        ) throw IOException()
    }

    private fun endpoint(host: String, port: Int) = "${host.lowercase(Locale.ROOT)}\n$port".encodeToByteArray()

    private fun encryptionKey(create: Boolean): SecretKey = synchronized(PairingHostSettingsStore::class.java) {
        val store = KeyStore.getInstance(PairingIdentity.KEYSTORE).apply { load(null) }
        val current = store.getKey(ALIAS, null)
        if (current is SecretKey) return@synchronized current
        if (!create || current != null) throw KeyStoreException()
        KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, PairingIdentity.KEYSTORE).apply {
            init(
                KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                    .setKeySize(256)
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .build(),
            )
        }.generateKey()
    }

    private companion object {
        const val ALIAS = "memolight-relay-credential"
        const val CIPHER = "AES/GCM/NoPadding"
        const val IV_LENGTH = 12
    }
}
