package io.github.tlno25.sonora

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import org.json.JSONObject
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal data class ServerCredentials(val server: String, val username: String, val password: String, val provider: String = "SUBSONIC") {
    override fun toString() = "ServerCredentials([redacted])"
}

/** One opt-in account, encrypted with an app-scoped, non-exportable Android Keystore key. */
internal class ServerCredentialStore(context: Context, namespace: String = "subsonic") {
    private val prefs = context.applicationContext.getSharedPreferences(
        if (namespace == "subsonic") "server_credentials" else "service_credentials_$namespace", Context.MODE_PRIVATE)
    private val alias = "sonora.$namespace.credentials.v1"
    private val aad = alias.toByteArray(Charsets.UTF_8)
    private fun keystore() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    private fun encode(bytes: ByteArray) = Base64.encodeToString(bytes, Base64.NO_WRAP)
    private fun decode(text: String) = Base64.decode(text, Base64.NO_WRAP)

    @Synchronized fun hasSaved() = prefs.contains("account")

    @Synchronized fun save(credentials: ServerCredentials) {
        val store = keystore()
        val key = store.getKey(alias, null) as? SecretKey
            ?: KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
                init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setKeySize(256)
                    .setRandomizedEncryptionRequired(true)
                    .build())
                generateKey()
            }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key)
        cipher.updateAAD(aad)
        val plaintext = JSONObject().put("server", credentials.server)
            .put("username", credentials.username).put("password", credentials.password).put("provider", credentials.provider)
            .toString().toByteArray(Charsets.UTF_8)
        val encrypted = try { cipher.doFinal(plaintext) } finally { plaintext.fill(0) }
        val envelope = JSONObject().put("iv", encode(cipher.iv)).put("data", encode(encrypted))
        check(prefs.edit().putString("account", envelope.toString()).commit()) { "Unable to save account" }
    }

    @Synchronized fun read(): ServerCredentials? {
        val envelope = prefs.getString("account", null)?.let(::JSONObject) ?: return null
        val key = keystore().getKey(alias, null) as? SecretKey ?: error("Saved account key unavailable")
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, decode(envelope.getString("iv"))))
        cipher.updateAAD(aad)
        val plaintext = cipher.doFinal(decode(envelope.getString("data")))
        return try {
            val account = JSONObject(String(plaintext, Charsets.UTF_8))
            ServerCredentials(account.getString("server"), account.getString("username"), account.getString("password"), account.optString("provider", "SUBSONIC"))
        } finally { plaintext.fill(0) }
    }

    @Synchronized fun forget() {
        check(prefs.edit().remove("account").commit()) { "Unable to remove saved account" }
    }
}
