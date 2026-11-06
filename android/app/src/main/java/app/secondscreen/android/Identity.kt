package app.secondscreen.android

import android.content.Context
import org.json.JSONObject
import java.io.File
import java.util.Base64

/**
 * This tablet's long-term X25519 key, in app-private storage. Its fingerprint is the tablet's device id on every
 * transport, so the Mac sees USB and Wi-Fi as two paths to the same screen.
 */
class LocalIdentity private constructor(val privateKey: ByteArray) {
    val publicKey: ByteArray = X25519.publicKey(privateKey)
    val deviceId: String = Fingerprint.deviceId(publicKey)
    val publicKeyBase64: String get() = Base64.getEncoder().encodeToString(publicKey)

    companion object {
        @Volatile private var cached: LocalIdentity? = null

        fun get(context: Context): LocalIdentity = cached ?: synchronized(this) {
            cached ?: load(File(context.filesDir, "identity.key")).also { cached = it }
        }

        private fun load(file: File): LocalIdentity {
            if (file.length() == 32L) return LocalIdentity(file.readBytes())
            val key = NoiseHandshake.randomKey()
            file.writeBytes(key)
            return LocalIdentity(key)
        }
    }
}

/** Macs this tablet trusts on Wi-Fi: paired with a code, or learned over the USB cable. */
class HostTrustStore(context: Context) {
    data class Host(val id: String, val publicKey: ByteArray, val name: String)

    private val prefs = context.getSharedPreferences("trusted_hosts", Context.MODE_PRIVATE)

    fun host(id: String): Host? {
        val json = prefs.getString(id, null)?.let { runCatching { JSONObject(it) }.getOrNull() } ?: return null
        val key = runCatching { Base64.getDecoder().decode(json.getString("publicKey")) }.getOrNull() ?: return null
        return Host(id, key, json.optString("name", "Mac"))
    }

    fun isTrusted(publicKey: ByteArray): Boolean = host(Fingerprint.deviceId(publicKey))?.publicKey?.contentEquals(publicKey) == true

    fun trust(publicKey: ByteArray, name: String) {
        val id = Fingerprint.deviceId(publicKey)
        val json = JSONObject().put("publicKey", Base64.getEncoder().encodeToString(publicKey)).put("name", name)
        prefs.edit().putString(id, json.toString()).apply()
    }

    fun forget(id: String) = prefs.edit().remove(id).apply()

    val hostIds: Set<String> get() = prefs.all.keys
}
