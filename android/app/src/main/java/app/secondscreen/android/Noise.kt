package app.secondscreen.android

import java.nio.ByteBuffer
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

// Noise Protocol Framework (revision 34), pattern XX: "Noise_XX_25519_AESGCM_SHA256", byte-compatible with the Mac
// implementation and verified against the cacophony test vectors (see NoiseTest).

class NoiseException(message: String) : SecurityException(message)

class CipherState(key: ByteArray?) {
    private val keySpec = key?.let { SecretKeySpec(it, "AES") }
    private val cipher: Cipher? = key?.let { Cipher.getInstance("AES/GCM/NoPadding") }
    private var nonce = 0L

    val hasKey: Boolean get() = keySpec != null

    fun encrypt(ad: ByteArray, plaintext: ByteArray, offset: Int = 0, length: Int = plaintext.size): ByteArray {
        val spec = keySpec ?: return plaintext.copyOfRange(offset, offset + length)
        val cipher = cipher!!
        cipher.init(Cipher.ENCRYPT_MODE, spec, GCMParameterSpec(TAG_BITS, nonceBytes()))
        if (ad.isNotEmpty()) cipher.updateAAD(ad)
        val output = cipher.doFinal(plaintext, offset, length)
        nonce++
        return output
    }

    fun decrypt(ad: ByteArray, ciphertext: ByteArray, offset: Int = 0, length: Int = ciphertext.size): ByteArray {
        val spec = keySpec ?: return ciphertext.copyOfRange(offset, offset + length)
        if (length < TAG_BYTES) throw NoiseException("ciphertext too short")
        val cipher = cipher!!
        cipher.init(Cipher.DECRYPT_MODE, spec, GCMParameterSpec(TAG_BITS, nonceBytes()))
        if (ad.isNotEmpty()) cipher.updateAAD(ad)
        val output = try {
            cipher.doFinal(ciphertext, offset, length)
        } catch (error: AEADBadTagException) {
            throw NoiseException("decryption failed")
        }
        nonce++
        return output
    }

    /** 32 zero bits followed by the 64-bit counter, big endian. */
    private fun nonceBytes(): ByteArray = ByteBuffer.allocate(12).putInt(0).putLong(nonce).array()

    companion object {
        const val TAG_BYTES = 16
        private const val TAG_BITS = 128
    }
}

private class SymmetricState(protocolName: String) {
    var chainingKey: ByteArray
    var hash: ByteArray
    var cipher = CipherState(null)

    init {
        val name = protocolName.toByteArray(Charsets.US_ASCII)
        hash = if (name.size <= 32) name.copyOf(32) else Hashing.sha256(name)
        chainingKey = hash
    }

    fun mixKey(inputKeyMaterial: ByteArray) {
        val (newChainingKey, tempKey) = hkdf(chainingKey, inputKeyMaterial)
        chainingKey = newChainingKey
        cipher = CipherState(tempKey)
    }

    fun mixHash(data: ByteArray) {
        hash = Hashing.sha256(hash, data)
    }

    fun encryptAndHash(plaintext: ByteArray): ByteArray {
        val ciphertext = cipher.encrypt(hash, plaintext)
        mixHash(ciphertext)
        return ciphertext
    }

    fun decryptAndHash(ciphertext: ByteArray): ByteArray {
        val plaintext = cipher.decrypt(hash, ciphertext)
        mixHash(ciphertext)
        return plaintext
    }

    fun split(): Pair<CipherState, CipherState> {
        val (first, second) = hkdf(chainingKey, ByteArray(0))
        return CipherState(first) to CipherState(second)
    }

    private fun hkdf(chainingKey: ByteArray, inputKeyMaterial: ByteArray): Pair<ByteArray, ByteArray> {
        val tempKey = Hashing.hmacSha256(chainingKey, inputKeyMaterial)
        val output1 = Hashing.hmacSha256(tempKey, byteArrayOf(1))
        val output2 = Hashing.hmacSha256(tempKey, output1, byteArrayOf(2))
        return output1 to output2
    }
}

/**
 * Noise XX:
 * ```
 * -> e
 * <- e, ee, s, es
 * -> s, se
 * ```
 * The tablet is the initiator; the responder role exists for tests.
 */
class NoiseHandshake(
    private val initiator: Boolean,
    private val staticPrivateKey: ByteArray,
    prologue: ByteArray,
    private val presetEphemeral: ByteArray? = null,
) {
    private val symmetric = SymmetricState(PROTOCOL_NAME)
    private val staticPublicKey = X25519.publicKey(staticPrivateKey)
    private var ephemeralPrivate: ByteArray? = null
    private var remoteEphemeral: ByteArray? = null
    var remoteStaticKey: ByteArray? = null
        private set
    private var messageIndex = 0

    init {
        symmetric.mixHash(prologue)
    }

    val isComplete: Boolean get() = messageIndex >= 3
    val handshakeHash: ByteArray get() = symmetric.hash

    private val ourTurn: Boolean get() = !isComplete && (initiator == (messageIndex % 2 == 0))

    fun writeMessage(payload: ByteArray = ByteArray(0)): ByteArray {
        if (!ourTurn) throw NoiseException("handshake message out of turn")
        val output = java.io.ByteArrayOutputStream()
        when (messageIndex) {
            0, 1 -> {
                val ephemeral = presetEphemeral ?: randomKey()
                ephemeralPrivate = ephemeral
                val publicKey = X25519.publicKey(ephemeral)
                output.write(publicKey)
                symmetric.mixHash(publicKey)
                if (messageIndex == 1) {
                    symmetric.mixKey(X25519.sharedSecret(ephemeral, remoteEphemeral!!))           // ee
                    output.write(symmetric.encryptAndHash(staticPublicKey))                      // s
                    symmetric.mixKey(X25519.sharedSecret(staticPrivateKey, remoteEphemeral!!))   // es (responder)
                }
            }
            2 -> {
                output.write(symmetric.encryptAndHash(staticPublicKey))                          // s
                symmetric.mixKey(X25519.sharedSecret(staticPrivateKey, remoteEphemeral!!))       // se (initiator)
            }
        }
        output.write(symmetric.encryptAndHash(payload))
        messageIndex++
        return output.toByteArray()
    }

    fun readMessage(message: ByteArray): ByteArray {
        if (isComplete || ourTurn) throw NoiseException("handshake message out of turn")
        var offset = 0
        fun take(count: Int): ByteArray {
            if (message.size - offset < count) throw NoiseException("truncated handshake message")
            return message.copyOfRange(offset, offset + count).also { offset += count }
        }
        when (messageIndex) {
            0 -> {
                remoteEphemeral = take(32).also { symmetric.mixHash(it) }
            }
            1 -> {
                val ephemeral = take(32).also { symmetric.mixHash(it) }
                remoteEphemeral = ephemeral
                symmetric.mixKey(X25519.sharedSecret(ephemeralPrivate!!, ephemeral))             // ee
                val remoteStatic = symmetric.decryptAndHash(take(32 + CipherState.TAG_BYTES))    // s
                remoteStaticKey = remoteStatic
                symmetric.mixKey(X25519.sharedSecret(ephemeralPrivate!!, remoteStatic))          // es (initiator)
            }
            2 -> {
                val remoteStatic = symmetric.decryptAndHash(take(32 + CipherState.TAG_BYTES))    // s
                remoteStaticKey = remoteStatic
                symmetric.mixKey(X25519.sharedSecret(ephemeralPrivate!!, remoteStatic))          // se (responder)
            }
        }
        val payload = symmetric.decryptAndHash(message.copyOfRange(offset, message.size))
        messageIndex++
        return payload
    }

    /** (send, receive) cipher states. */
    fun split(): Pair<CipherState, CipherState> {
        if (!isComplete) throw NoiseException("handshake not complete")
        val (initiatorToResponder, responderToInitiator) = symmetric.split()
        return if (initiator) initiatorToResponder to responderToInitiator else responderToInitiator to initiatorToResponder
    }

    companion object {
        const val PROTOCOL_NAME = "Noise_XX_25519_AESGCM_SHA256"
        val PROLOGUE: ByteArray = "SecondScreen/1".toByteArray(Charsets.US_ASCII)

        fun randomKey(): ByteArray = ByteArray(32).also { java.security.SecureRandom().nextBytes(it) }
    }
}
