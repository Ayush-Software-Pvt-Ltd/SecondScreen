package app.secondscreen.android

import java.io.DataInputStream
import java.io.EOFException
import java.io.InputStream
import java.io.OutputStream

/**
 * Noise XX over another transport, exactly as the Mac's SecureStream: every record is a u16 big-endian length plus
 * body; the first three are the handshake, then each record is an AES-GCM message of at most 65 519 plaintext bytes.
 * The constructor performs the handshake (blocking) as the initiator.
 */
class NoiseTransport(private val inner: Transport, staticPrivateKey: ByteArray) : Transport {
    val remoteStaticKey: ByteArray
    val handshakeHash: ByteArray
    private val sendCipher: CipherState
    private val receiveCipher: CipherState
    private val records = DataInputStream(inner.input)

    init {
        val handshake = NoiseHandshake(initiator = true, staticPrivateKey = staticPrivateKey, prologue = NoiseHandshake.PROLOGUE)
        writeRecords(listOf(handshake.writeMessage()))
        handshake.readMessage(readRecord())
        writeRecords(listOf(handshake.writeMessage()))
        remoteStaticKey = handshake.remoteStaticKey ?: throw NoiseException("no remote static key")
        handshakeHash = handshake.handshakeHash
        val (send, receive) = handshake.split()
        sendCipher = send
        receiveCipher = receive
    }

    val remoteDeviceId: String get() = Fingerprint.deviceId(remoteStaticKey)
    override val description: String get() = inner.description

    override val input: InputStream = object : InputStream() {
        private var plaintext = ByteArray(0)
        private var position = 0

        override fun read(): Int {
            if (!fill()) return -1
            return plaintext[position++].toInt() and 0xFF
        }

        override fun read(target: ByteArray, offset: Int, length: Int): Int {
            if (length == 0) return 0
            if (!fill()) return -1
            val count = minOf(length, plaintext.size - position)
            System.arraycopy(plaintext, position, target, offset, count)
            position += count
            return count
        }

        override fun available(): Int = plaintext.size - position

        private fun fill(): Boolean {
            while (position >= plaintext.size) {
                val record = try {
                    readRecord()
                } catch (end: EOFException) {
                    return false
                }
                plaintext = receiveCipher.decrypt(ByteArray(0), record)
                position = 0
            }
            return true
        }
    }

    override val output: OutputStream = object : OutputStream() {
        override fun write(value: Int) = write(byteArrayOf(value.toByte()), 0, 1)

        override fun write(bytes: ByteArray, offset: Int, length: Int) {
            val encrypted = ArrayList<ByteArray>(length / MAX_PLAINTEXT + 1)
            var start = offset
            val end = offset + length
            synchronized(sendCipher) {
                while (start < end) {
                    val count = minOf(MAX_PLAINTEXT, end - start)
                    encrypted.add(sendCipher.encrypt(ByteArray(0), bytes, start, count))
                    start += count
                }
                writeRecords(encrypted)
            }
        }

        override fun flush() = inner.output.flush()
    }

    private fun readRecord(): ByteArray {
        val length = records.readUnsignedShort()
        val body = ByteArray(length)
        records.readFully(body)
        return body
    }

    /** Writes records in a single call so a message's records reach the socket together. */
    private fun writeRecords(bodies: List<ByteArray>) {
        val frame = ByteArray(bodies.sumOf { it.size + 2 })
        var position = 0
        for (body in bodies) {
            frame[position] = (body.size ushr 8).toByte()
            frame[position + 1] = body.size.toByte()
            System.arraycopy(body, 0, frame, position + 2, body.size)
            position += body.size + 2
        }
        inner.output.write(frame)
        inner.output.flush()
    }

    override fun close() = inner.close()

    companion object {
        const val MAX_PLAINTEXT = 65535 - CipherState.TAG_BYTES
    }
}
