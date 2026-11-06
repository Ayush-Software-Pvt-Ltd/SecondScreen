package app.secondscreen.android

import org.json.JSONArray
import org.json.JSONObject
import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder

/** Wire protocol shared with the Mac app (see docs/PROTOCOL.md). */
object Wire {
    const val PROTOCOL_VERSION = 1
    const val HEADER_SIZE = 5
    const val MAX_PAYLOAD = 32 * 1024 * 1024
    const val LOCAL_TCP_PORT = 47800
    /** The Mac sends this raw marker before its HELLO; see MessageReader.skipToSyncMarker. */
    val SYNC_MARKER: ByteArray = "SECONDSCREENSYNC".toByteArray(Charsets.US_ASCII)

    const val HELLO = 0x01
    const val PAIR = 0x02
    const val SESSION_STATE = 0x03
    const val DISPLAY_INFO = 0x10
    const val STREAM_START = 0x11
    const val STREAM_STOP = 0x12
    const val VIDEO_FRAME = 0x20
    const val FRAME_ACK = 0x21
    const val KEYFRAME_REQUEST = 0x22
    const val PING = 0x30
    const val PONG = 0x31
    const val STATS = 0x32
    const val ACTIVATE = 0x40
    const val BYE = 0x41
    const val AUDIO_START = 0x50
    const val AUDIO_FRAME = 0x51
    const val AUDIO_STOP = 0x52

    /** The audio format of protocol version 1: 48 kHz stereo, interleaved signed 16-bit little-endian samples. */
    const val AUDIO_CODEC = "pcm_s16le"
    const val AUDIO_SAMPLE_RATE = 48_000
    const val AUDIO_CHANNELS = 2

    /** Not a real message type: the first byte ('S') of the sync marker, which MessageReader reports as a message. */
    const val SYNC = 0x53

    val KNOWN_TYPES = setOf(
        HELLO, PAIR, SESSION_STATE, DISPLAY_INFO, STREAM_START, STREAM_STOP, VIDEO_FRAME, FRAME_ACK, KEYFRAME_REQUEST,
        PING, PONG, STATS, ACTIVATE, BYE, AUDIO_START, AUDIO_FRAME, AUDIO_STOP,
    )
}

class WireMessage(val type: Int, val payload: ByteArray)

class ProtocolException(message: String) : IOException(message)

/** Reads framed messages: 1-byte type, 4-byte big-endian length, payload. */
class MessageReader(private val input: InputStream) {
    private val header = ByteArray(Wire.HEADER_SIZE)

    /**
     * Discards bytes until the sync marker. A reopened accessory can deliver the tail of a message from the
     * previous session first; the marker shows where the Mac's fresh HELLO starts. Returns the number of bytes skipped.
     */
    fun skipToSyncMarker(): Long {
        val marker = Wire.SYNC_MARKER
        var matched = 0
        var skipped = 0L
        while (matched < marker.size) {
            val value = input.read()
            if (value < 0) throw EOFException("connection closed")
            val byte = value.toByte()
            matched = when {
                byte == marker[matched] -> matched + 1
                byte == marker[0] -> 1
                else -> 0
            }
            skipped++
        }
        return skipped - marker.size
    }

    fun read(): WireMessage {
        readFully(header, header.size)
        val type = header[0].toInt() and 0xFF
        if (type == Wire.SYNC) {
            // The Mac greets (again) with the 16-byte sync marker; 0x53 is never a message type, so this is unambiguous.
            val marker = Wire.SYNC_MARKER
            val rest = ByteArray(marker.size - Wire.HEADER_SIZE)
            readFully(rest, rest.size)
            if (!(header + rest).contentEquals(marker)) throw ProtocolException("corrupt sync marker")
            return WireMessage(Wire.SYNC, ByteArray(0))
        }
        if (type !in Wire.KNOWN_TYPES) throw ProtocolException("unknown message type $type")
        val length = ByteBuffer.wrap(header, 1, 4).order(ByteOrder.BIG_ENDIAN).int
        if (length < 0 || length > Wire.MAX_PAYLOAD) throw ProtocolException("payload too large: $length")
        val payload = ByteArray(length)
        readFully(payload, length)
        return WireMessage(type, payload)
    }

    private fun readFully(buffer: ByteArray, length: Int) {
        var offset = 0
        while (offset < length) {
            val count = input.read(buffer, offset, length - offset)
            if (count < 0) throw EOFException("connection closed")
            offset += count
        }
    }
}

/** Writes framed messages. Each message is handed to the stream in one write (one USB transfer). */
class MessageWriter(private val output: OutputStream) {
    @Synchronized
    fun write(type: Int, payload: ByteArray = ByteArray(0)) {
        val frame = ByteArray(Wire.HEADER_SIZE + payload.size)
        frame[0] = type.toByte()
        ByteBuffer.wrap(frame, 1, 4).order(ByteOrder.BIG_ENDIAN).putInt(payload.size)
        System.arraycopy(payload, 0, frame, Wire.HEADER_SIZE, payload.size)
        output.write(frame)
        output.flush()
    }

    fun writeJson(type: Int, json: JSONObject) = write(type, json.toString().toByteArray(Charsets.UTF_8))
}

data class StreamConfig(
    val streamId: Long,
    val codec: String,
    val width: Int,
    val height: Int,
    val fps: Int,
    val colorSpace: String,
    val fullRange: Boolean,
) {
    val mimeType: String get() = if (codec == "hevc") "video/hevc" else "video/avc"

    companion object {
        fun parse(json: JSONObject) = StreamConfig(
            streamId = json.getLong("streamId"),
            codec = json.getString("codec"),
            width = json.getInt("width"),
            height = json.getInt("height"),
            fps = json.optInt("fps", 60),
            colorSpace = json.optString("colorSpace", "sRGB"),
            fullRange = json.optBoolean("fullRange", true),
        )
    }
}

/** One encoded frame; NAL units carry 4-byte big-endian length prefixes on the wire. */
class VideoFramePacket(
    val streamId: Long,
    val frameId: Long,
    val captureTimeNanos: Long,
    val isKeyframe: Boolean,
    val parameterSets: List<ByteArray>,
    val nalData: ByteArray,
    val nalOffset: Int,
) {
    val nalLength: Int get() = nalData.size - nalOffset

    companion object {
        fun parse(payload: ByteArray): VideoFramePacket {
            val buffer = ByteBuffer.wrap(payload).order(ByteOrder.BIG_ENDIAN)
            if (payload.size < 22) throw ProtocolException("short video frame")
            val streamId = buffer.int.toLong() and 0xFFFFFFFFL
            val frameId = buffer.long
            val capture = buffer.long
            val flags = buffer.get().toInt()
            val count = buffer.get().toInt() and 0xFF
            val sets = ArrayList<ByteArray>(count)
            repeat(count) {
                if (buffer.remaining() < 2) throw ProtocolException("truncated parameter set")
                val length = buffer.short.toInt() and 0xFFFF
                if (buffer.remaining() < length) throw ProtocolException("truncated parameter set")
                val set = ByteArray(length)
                buffer.get(set)
                sets.add(set)
            }
            return VideoFramePacket(streamId, frameId, capture, flags and 1 != 0, sets, payload, buffer.position())
        }
    }
}

data class AudioConfig(val streamId: Long, val codec: String, val sampleRate: Int, val channels: Int) {
    val isSupported: Boolean get() = codec == Wire.AUDIO_CODEC && sampleRate == Wire.AUDIO_SAMPLE_RATE && channels == Wire.AUDIO_CHANNELS

    companion object {
        fun parse(json: JSONObject) = AudioConfig(
            streamId = json.getLong("streamId"),
            codec = json.getString("codec"),
            sampleRate = json.getInt("sampleRate"),
            channels = json.getInt("channels"),
        )
    }
}

/** `u32 streamId, u64 captureTimeNanos (Mac clock), then interleaved 16-bit little-endian samples`. */
class AudioFramePacket(val streamId: Long, val captureTimeNanos: Long, val data: ByteArray, val pcmOffset: Int) {
    val frameCount: Int get() = (data.size - pcmOffset) / BYTES_PER_FRAME

    companion object {
        const val BYTES_PER_FRAME = Wire.AUDIO_CHANNELS * 2

        fun parse(payload: ByteArray): AudioFramePacket {
            if (payload.size < 12) throw ProtocolException("short audio frame")
            val buffer = ByteBuffer.wrap(payload).order(ByteOrder.BIG_ENDIAN)
            val streamId = buffer.int.toLong() and 0xFFFFFFFFL
            val capture = buffer.long
            if ((payload.size - 12) % BYTES_PER_FRAME != 0) throw ProtocolException("audio frame of ${payload.size - 12} bytes")
            return AudioFramePacket(streamId, capture, payload, 12)
        }
    }
}

object NalUnits {
    private val START_CODE = byteArrayOf(0, 0, 0, 1)

    /** Rewrites 4-byte length prefixes as Annex B start codes, in place. */
    fun toAnnexBInPlace(data: ByteArray, start: Int, end: Int = data.size) {
        var offset = start
        while (offset < end) {
            if (offset + 4 > end) throw ProtocolException("truncated NAL length")
            val length = ((data[offset].toInt() and 0xFF) shl 24) or ((data[offset + 1].toInt() and 0xFF) shl 16) or
                ((data[offset + 2].toInt() and 0xFF) shl 8) or (data[offset + 3].toInt() and 0xFF)
            if (length <= 0 || offset + 4 + length > end) throw ProtocolException("bad NAL length $length")
            data[offset] = 0; data[offset + 1] = 0; data[offset + 2] = 0; data[offset + 3] = 1
            offset += 4 + length
        }
    }

    /** Concatenates raw parameter sets as Annex B (for codec-specific data). */
    fun annexB(sets: List<ByteArray>): ByteArray {
        val output = ByteArray(sets.sumOf { it.size + 4 })
        var offset = 0
        for (set in sets) {
            System.arraycopy(START_CODE, 0, output, offset, 4)
            System.arraycopy(set, 0, output, offset + 4, set.size)
            offset += set.size + 4
        }
        return output
    }
}

object BinaryMessages {
    fun frameAck(streamId: Long, frameId: Long): ByteArray =
        ByteBuffer.allocate(12).order(ByteOrder.BIG_ENDIAN).putInt(streamId.toInt()).putLong(frameId).array()

    fun ping(sentAt: Long): ByteArray = ByteBuffer.allocate(8).order(ByteOrder.BIG_ENDIAN).putLong(sentAt).array()

    fun pong(pingSentAt: Long, respondedAt: Long): ByteArray =
        ByteBuffer.allocate(16).order(ByteOrder.BIG_ENDIAN).putLong(pingSentAt).putLong(respondedAt).array()

    fun parsePong(payload: ByteArray): Pair<Long, Long> {
        val buffer = ByteBuffer.wrap(payload).order(ByteOrder.BIG_ENDIAN)
        return buffer.long to buffer.long
    }

    fun parsePing(payload: ByteArray): Long = ByteBuffer.wrap(payload).order(ByteOrder.BIG_ENDIAN).long
}

fun jsonArrayOf(values: List<String>): JSONArray = JSONArray().apply { values.forEach { put(it) } }

/**
 * NTP-style clock offset between this device's monotonic clock and the Mac's, from ping/pong round trips.
 * Keeps the sample with the smallest round trip in a 20 s window.
 */
class ClockSync {
    private data class Sample(val rtt: Long, val offset: Long, val takenAt: Long)

    private val samples = ArrayDeque<Sample>()

    @Synchronized
    fun add(pingSentAt: Long, remoteRespondedAt: Long, receivedAt: Long) {
        if (receivedAt < pingSentAt) return
        val rtt = receivedAt - pingSentAt
        val offset = remoteRespondedAt - (pingSentAt / 2 + receivedAt / 2)
        samples.addLast(Sample(rtt, offset, receivedAt))
        while (samples.isNotEmpty() && receivedAt - samples.first().takenAt > 20_000_000_000L) samples.removeFirst()
    }

    /** remoteClock - localClock, or null before the first round trip. */
    @get:Synchronized
    val offset: Long? get() = samples.minByOrNull { it.rtt }?.offset

    @get:Synchronized
    val latestRttMillis: Double? get() = samples.lastOrNull()?.let { it.rtt / 1_000_000.0 }

    fun localTime(remote: Long): Long? = offset?.let { remote - it }
}
