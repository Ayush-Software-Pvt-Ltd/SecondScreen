package app.secondscreen.android

import org.json.JSONObject
import java.nio.ByteBuffer
import java.util.Base64

/**
 * Numeric-comparison pairing, display side (see docs/PROTOCOL.md). Byte-compatible with the Mac's PairingSession;
 * the shared test vector lives in both test suites.
 */
object PairingCrypto {
    fun commitment(handshakeHash: ByteArray, displayNonce: ByteArray): ByteArray =
        Hashing.sha256("SecondScreen pairing commit v1".toByteArray(), handshakeHash, displayNonce)

    fun code(handshakeHash: ByteArray, displayNonce: ByteArray, hostNonce: ByteArray): String {
        val digest = Hashing.sha256("SecondScreen pairing code v1".toByteArray(), handshakeHash, displayNonce, hostNonce)
        val value = ByteBuffer.wrap(digest, 0, 8).long
        return "%06d".format(java.lang.Long.remainderUnsigned(value, 1_000_000))
    }

    fun formatted(code: String): String = if (code.length == 6) "${code.substring(0, 3)} ${code.substring(3)}" else code
}

class PairingSession(private val handshakeHash: ByteArray, private val nonce: ByteArray = NoiseHandshake.randomKey()) {
    sealed interface Event {
        data class Send(val message: JSONObject) : Event
        data class ShowCode(val code: String) : Event
        data object Paired : Event
        data class Failed(val reason: String) : Event
    }

    private var hostNonce: ByteArray? = null
    private var localAccepted = false
    private var remoteAccepted = false
    var code: String? = null
        private set
    var finished = false
        private set

    fun start(): List<Event> = listOf(Event.Send(message("commit", PairingCrypto.commitment(handshakeHash, nonce))))

    fun handle(message: JSONObject): List<Event> {
        if (finished) return emptyList()
        return when (message.optString("step")) {
            "nonce" -> {
                val value = decode(message) ?: return fail("Unexpected pairing data.")
                if (hostNonce != null || value.size != 32) return fail("Unexpected pairing data.")
                hostNonce = value
                val code = PairingCrypto.code(handshakeHash, nonce, value)
                this.code = code
                listOf(Event.Send(message("reveal", nonce)), Event.ShowCode(code))
            }
            "confirm" -> {
                if (code == null) return fail("Unexpected pairing data.")
                if (!message.optBoolean("accepted", false)) return fail("Pairing was declined on the Mac.")
                remoteAccepted = true
                completeIfReady()
            }
            else -> fail("Unexpected pairing data.")
        }
    }

    fun userResponded(accepted: Boolean): List<Event> {
        if (finished || code == null) return emptyList()
        val confirm = Event.Send(JSONObject().put("step", "confirm").put("accepted", accepted))
        if (!accepted) {
            finished = true
            return listOf(confirm, Event.Failed("Pairing was declined."))
        }
        localAccepted = true
        return listOf(confirm) + completeIfReady()
    }

    private fun completeIfReady(): List<Event> {
        if (!localAccepted || !remoteAccepted) return emptyList()
        finished = true
        return listOf(Event.Paired)
    }

    private fun fail(reason: String): List<Event> {
        finished = true
        return listOf(Event.Failed(reason))
    }

    private fun message(step: String, value: ByteArray) =
        JSONObject().put("step", step).put("value", Base64.getEncoder().encodeToString(value))

    private fun decode(message: JSONObject): ByteArray? =
        runCatching { Base64.getDecoder().decode(message.getString("value")) }.getOrNull()
}
