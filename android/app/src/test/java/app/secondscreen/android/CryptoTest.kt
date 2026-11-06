package app.secondscreen.android

import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.Closeable
import java.io.DataInputStream
import java.io.InputStream
import java.io.OutputStream
import java.io.PipedInputStream
import java.io.PipedOutputStream
import kotlin.concurrent.thread

class CryptoTest {
    @Test
    fun x25519MatchesRfc7748() {
        val alicePrivate = "77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a".hexToBytes()
        val bobPrivate = "5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb".hexToBytes()
        assertEquals("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a", X25519.publicKey(alicePrivate).toHex())
        assertEquals("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f", X25519.publicKey(bobPrivate).toHex())
        val shared = "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742"
        assertEquals(shared, X25519.sharedSecret(alicePrivate, X25519.publicKey(bobPrivate)).toHex())
        assertEquals(shared, X25519.sharedSecret(bobPrivate, X25519.publicKey(alicePrivate)).toHex())
    }

    @Test(expected = SecurityException::class)
    fun rejectsLowOrderPoint() {
        X25519.sharedSecret(NoiseHandshake.randomKey(), ByteArray(32))
    }

    /** Vector "Noise_XX_25519_AESGCM_SHA256" from cacophony, the same one the Mac's NoiseTests use. */
    @Test
    fun noiseMatchesCacophonyVector() {
        val prologue = "4a6f686e2047616c74".hexToBytes()
        val initiator = NoiseHandshake(true, "e61ef9919cde45dd5f82166404bd08e38bceb5dfdfded0a34c8df7ed542214d1".hexToBytes(), prologue,
            "893e28b9dc6ca8d611ab664754b8ceb7bac5117349a4439a6b0569da977c464a".hexToBytes())
        val responder = NoiseHandshake(false, "4a3acbfdb163dec651dfa3194dece676d437029c62a408b4c5ea9114246e4893".hexToBytes(), prologue,
            "bbdb4cdbd309f1a1f2e1456967fe288cadd6f712d65dc7b7793d5e63da6b375b".hexToBytes())
        val messages = listOf(
            "4c756477696720766f6e204d69736573" to "ca35def5ae56cec33dc2036731ab14896bc4c75dbb07a61f879f8e3afa4c79444c756477696720766f6e204d69736573",
            "4d757272617920526f746862617264" to "95ebc60d2b1fa672c1f46a8aa265ef51bfe38e7ccb39ec5be34069f144808843757117acceb05bd7a45733bc22015c97a9d0cbaf41b80446d5988ff5127235d76b79eade70f473d6a4ef521fdcbeda5340d01e028ba793fc059f2724a83af05f12dda0448a7621a926b379a92477fd",
            "462e20412e20486179656b" to "c90f1cf77eba4e50edb038991565e36c9758943a989229b6051244dc4fbecb6946744b401af2ee1a5881b65fbb87fd07cb6a328ececc9ce6ce84c399dc332d4fd521fa4bb7f467ce909395",
            "4361726c204d656e676572" to "bc3fa77f6aca3e8466d7dc6bea10013e88a6a29add5132b461806c",
            "4a65616e2d426170746973746520536179" to "250b01074cdfe0df2ecf8ccbf1737b15a2ddb5b52fd9a396604e9c793cee3b3bb9",
            "457567656e2042f6686d20766f6e2042617765726b" to "449d4d433b3cdc3d02bf6fc881774b9df54366ebcffb9689bb13f14709822cd7ef42bcdb4d",
        )
        for (index in 0 until 3) {
            val (writer, reader) = if (index % 2 == 0) initiator to responder else responder to initiator
            val payload = messages[index].first.hexToBytes()
            val wire = writer.writeMessage(payload)
            assertEquals("handshake message $index", messages[index].second, wire.toHex())
            assertArrayEquals(payload, reader.readMessage(wire))
        }
        assertEquals("1b7aefb1125762aa21a252890d00af54519638b76437444538f9a52f21e2e0dc", initiator.handshakeHash.toHex())
        val (initiatorSend, initiatorReceive) = initiator.split()
        val (responderSend, responderReceive) = responder.split()
        for (index in 3 until 6) {
            val payload = messages[index].first.hexToBytes()
            val (sender, receiver) = if (index % 2 == 0) initiatorSend to responderReceive else responderSend to initiatorReceive
            val wire = sender.encrypt(ByteArray(0), payload)
            assertEquals("transport message $index", messages[index].second, wire.toHex())
            assertArrayEquals(payload, receiver.decrypt(ByteArray(0), wire))
        }
    }

    @Test(expected = NoiseException::class)
    fun rejectsTamperedTransportMessage() {
        val key = ByteArray(32) { it.toByte() }
        val wire = CipherState(key).encrypt(ByteArray(0), "hello".toByteArray())
        wire[0] = (wire[0].toInt() xor 1).toByte()
        CipherState(key).decrypt(ByteArray(0), wire)
    }

    /** Shared with the Mac's PairingTests.crossPlatformVector. */
    @Test
    fun pairingCodeMatchesMac() {
        val h = ByteArray(32) { 0x11 }
        val nd = ByteArray(32) { 0x22 }
        val nh = ByteArray(32) { 0x33 }
        assertEquals("991976", PairingCrypto.code(h, nd, nh))
        assertEquals("159f6416d2d5163fe3d825fbc282aa8b0336dd54ceb8957fd316503cf406c62f", PairingCrypto.commitment(h, nd).toHex())
        assertEquals("991 976", PairingCrypto.formatted("991976"))
    }

    @Test
    fun pairingFlowCompletesWhenBothConfirm() {
        val hash = ByteArray(32) { 7 }
        val session = PairingSession(hash, nonce = ByteArray(32) { 0x22 })
        val commit = (session.start().single() as PairingSession.Event.Send).message
        assertEquals("commit", commit.getString("step"))
        val nonce = JSONObject().put("step", "nonce").put("value", java.util.Base64.getEncoder().encodeToString(ByteArray(32) { 0x33 }))
        val events = session.handle(nonce)
        assertTrue(events.any { it is PairingSession.Event.ShowCode })
        assertTrue(session.userResponded(true).none { it == PairingSession.Event.Paired })
        assertTrue(session.handle(JSONObject().put("step", "confirm").put("accepted", true)).contains(PairingSession.Event.Paired))
    }

    @Test
    fun deviceIdIsFingerprintOfPublicKey() {
        val key = "8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a".hexToBytes()
        assertEquals(Hashing.sha256(key).copyOf(16).toHex(), Fingerprint.deviceId(key))
        assertEquals(32, Fingerprint.deviceId(key).length)
    }

    /** The encrypted transport against a test responder speaking the Mac's record format. */
    @Test
    fun noiseTransportRoundTrip() {
        val toResponder = PipedInputStream(1 shl 20)
        val fromInitiator = PipedOutputStream(toResponder)
        val toInitiator = PipedInputStream(1 shl 20)
        val fromResponder = PipedOutputStream(toInitiator)
        val responderKey = NoiseHandshake.randomKey()
        val initiatorKey = NoiseHandshake.randomKey()

        val responder = thread {
            val input = DataInputStream(toResponder)
            fun read(): ByteArray = ByteArray(input.readUnsignedShort()).also { input.readFully(it) }
            fun write(body: ByteArray) {
                fromResponder.write(byteArrayOf((body.size ushr 8).toByte(), body.size.toByte()) + body)
                fromResponder.flush()
            }
            val handshake = NoiseHandshake(false, responderKey, NoiseHandshake.PROLOGUE)
            handshake.readMessage(read())
            write(handshake.writeMessage())
            handshake.readMessage(read())
            val (send, receive) = handshake.split()
            // Echo everything back, record by record, until a 200 000-byte message has been reassembled.
            var total = 0
            while (total < 200_000 + 5) {
                val plaintext = receive.decrypt(ByteArray(0), read())
                total += plaintext.size
                write(send.encrypt(ByteArray(0), plaintext))
            }
        }

        val pipe = object : Transport, Closeable {
            override val input: InputStream = toInitiator
            override val output: OutputStream = fromInitiator
            override val description = "pipe"
            override fun close() {}
        }
        val transport = NoiseTransport(pipe, initiatorKey)
        assertArrayEquals(X25519.publicKey(responderKey), transport.remoteStaticKey)
        val payload = ByteArray(200_000) { (it % 251).toByte() }
        MessageWriter(transport.output).write(Wire.HELLO, payload)
        val echoed = MessageReader(transport.input).read()
        assertEquals(Wire.HELLO, echoed.type)
        assertArrayEquals(payload, echoed.payload)
        responder.join(5_000)
    }
}
