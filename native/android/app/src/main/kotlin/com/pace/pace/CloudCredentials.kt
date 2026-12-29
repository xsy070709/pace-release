package com.pace.pace

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal object CloudCredentials {
    private const val alias = "pace_cloud_session"

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, "pace/cloud_credentials").setMethodCallHandler { call, result ->
            val seal = call.method == "seal"
            if (!seal && call.method != "open") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            try {
                val bytes = call.arguments as ByteArray
                require(bytes.size in 1..8192)
                val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
                val key = store.getKey(alias, null) as? SecretKey
                val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                if (seal) {
                    val secret = key ?: KeyGenerator.getInstance("AES", "AndroidKeyStore").run {
                        init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
                        generateKey()
                    }
                    cipher.init(Cipher.ENCRYPT_MODE, secret)
                    result.success(cipher.iv + cipher.doFinal(bytes))
                } else {
                    require(key != null && bytes.size >= 28)
                    cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, bytes.copyOfRange(0, 12)))
                    result.success(cipher.doFinal(bytes, 12, bytes.size - 12))
                }
            } catch (_: Exception) {
                result.error("credentials", null, null)
            }
        }
    }
}
