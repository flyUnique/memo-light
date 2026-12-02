package com.memolight.android.pairing

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.net.Socket
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.PrivateKey
import java.security.Principal
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import javax.net.ssl.KeyManager
import javax.net.ssl.SSLContext
import javax.net.ssl.X509KeyManager
import javax.security.auth.x500.X500Principal

internal class PairingIdentity(val context: SSLContext, val fingerprint: ByteArray) {
    companion object {
        private const val ALIAS = "memolight-pairing-identity"
        internal const val KEYSTORE = "AndroidKeyStore"

        @Synchronized
        fun load(): PairingIdentity {
            val store = KeyStore.getInstance(KEYSTORE).apply { load(null) }
            if (!store.containsAlias(ALIAS)) {
                KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, KEYSTORE).apply {
                    initialize(
                        KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_SIGN)
                            .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                            .setDigests(KeyProperties.DIGEST_NONE, KeyProperties.DIGEST_SHA256)
                            .setCertificateSubject(X500Principal("CN=Memolight"))
                            .build(),
                    )
                }.generateKeyPair()
            }
            val entry = store.getEntry(ALIAS, null) as? KeyStore.PrivateKeyEntry
                ?: throw java.security.KeyStoreException()
            val certificate = entry.certificate as X509Certificate
            val manager = object : X509KeyManager {
                override fun getClientAliases(type: String, issuers: Array<out Principal>?) = null
                override fun chooseClientAlias(types: Array<out String>, issuers: Array<out Principal>?, socket: Socket?) = null
                override fun getServerAliases(type: String, issuers: Array<out Principal>?) =
                    if (type == "EC") arrayOf(ALIAS) else null
                override fun chooseServerAlias(type: String, issuers: Array<out Principal>?, socket: Socket?) =
                    getServerAliases(type, issuers)?.firstOrNull()
                override fun getCertificateChain(alias: String): Array<X509Certificate>? =
                    if (alias == ALIAS) arrayOf(certificate) else null
                override fun getPrivateKey(alias: String): PrivateKey? = if (alias == ALIAS) entry.privateKey else null
            }
            val context = SSLContext.getInstance("TLSv1.3").apply { init(arrayOf<KeyManager>(manager), null, null) }
            return PairingIdentity(context, MessageDigest.getInstance("SHA-256").digest(certificate.encoded))
        }
    }
}
