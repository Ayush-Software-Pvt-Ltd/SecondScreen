package app.secondscreen.android

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Plays the Mac's sound through a low-latency AudioTrack.
 *
 * Packets arrive on a connection's reader thread and are written without blocking: the track's buffer is the jitter
 * buffer, and a PlayoutController keeps the amount queued in it near a small target.
 */
class AudioPlayer {
    private val lock = Any()
    // Guarded by lock.
    private var track: AudioTrack? = null
    private var controller: PlayoutController? = null
    private var streamId = -1L
    private var written = 0L
    private var headBase = 0L
    private var lastHead = 0L
    private var samples = ShortArray(4096 * Wire.AUDIO_CHANNELS)
    private var resampled = ShortArray(4096 * Wire.AUDIO_CHANNELS)
    private val silence = ShortArray(4096 * Wire.AUDIO_CHANNELS)
    private var lastReport = 0L

    /** Starts a stream; repeating the current stream's start (the Mac does that after switching paths) keeps playing. */
    fun start(config: AudioConfig, cable: Boolean) = synchronized(lock) {
        if (!config.isSupported) {
            AppLog.w(TAG, "Unsupported sound stream ${config.codec} ${config.sampleRate} Hz ${config.channels} ch")
            return
        }
        if (config.streamId == streamId && track != null) return
        releaseLocked()
        val track = runCatching { buildTrack() }.getOrElse { error ->
            AppLog.w(TAG, "Could not open sound output: $error")
            return
        }
        this.track = track
        streamId = config.streamId
        controller = PlayoutController(targetSeconds = if (cable) 0.03 else 0.05)
        written = 0
        headBase = 0
        lastHead = 0
        AppLog.i(TAG, "Playing sound from the Mac (stream ${config.streamId}, ${if (cable) 30 else 50} ms buffer, ${track.bufferCapacityInFrames} frame track)")
    }

    /** Reader thread. */
    fun push(packet: AudioFramePacket) = synchronized(lock) {
        val track = track ?: return
        val controller = controller ?: return
        if (packet.streamId != streamId) return
        val frames = packet.frameCount
        if (frames <= 0) return
        val queued = (written - playedFrames(track)).coerceIn(0, Int.MAX_VALUE.toLong()).toInt()
        when (val action = controller.decide(queued, frames)) {
            PlayoutController.Action.Drop -> Unit
            is PlayoutController.Action.Prime -> {
                writeSilence(track, action.silence)
                writePacket(track, packet, frames)
                if (track.playState != AudioTrack.PLAYSTATE_PLAYING) track.play()
            }
            is PlayoutController.Action.Write -> writePacket(track, packet, action.frames)
        }
        val now = System.nanoTime()
        if (now - lastReport > 10_000_000_000L) {
            lastReport = now
            AppLog.i(TAG, "Sound: queued ${queued * 1000 / Wire.AUDIO_SAMPLE_RATE} ms, target ${(controller.targetSeconds * 1000).toInt()} ms, " +
                "underruns ${controller.underruns}, dropped ${controller.dropped}")
        }
    }

    fun stop() = synchronized(lock) {
        if (track != null) AppLog.i(TAG, "Sound stopped")
        releaseLocked()
    }

    // MARK: - Lock held

    private fun releaseLocked() {
        track?.let { runCatching { it.pause(); it.flush(); it.release() } }
        track = null
        controller = null
        streamId = -1
    }

    private fun buildTrack(): AudioTrack {
        val format = AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setSampleRate(Wire.AUDIO_SAMPLE_RATE)
            .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
            .build()
        val attributes = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE)
            .build()
        // Room for half a second, far more than the controller ever queues, so writes never block the reader.
        val minimum = AudioTrack.getMinBufferSize(Wire.AUDIO_SAMPLE_RATE, AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_16BIT)
        val capacity = maxOf(minimum, Wire.AUDIO_SAMPLE_RATE / 2 * AudioFramePacket.BYTES_PER_FRAME)
        val track = AudioTrack.Builder()
            .setAudioAttributes(attributes)
            .setAudioFormat(format)
            .setBufferSizeInBytes(capacity)
            .setTransferMode(AudioTrack.MODE_STREAM)
            .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
            .build()
        track.setBufferSizeInFrames(track.bufferCapacityInFrames)
        return track
    }

    /** Frames the track has played, widened past the 32-bit wrap of playbackHeadPosition. */
    private fun playedFrames(track: AudioTrack): Long {
        val head = track.playbackHeadPosition.toLong() and 0xFFFFFFFFL
        if (head < lastHead) headBase += 1L shl 32
        lastHead = head
        return headBase + head
    }

    private fun writeSilence(track: AudioTrack, frames: Int) {
        var remaining = frames
        while (remaining > 0) {
            val count = minOf(remaining, silence.size / Wire.AUDIO_CHANNELS)
            val result = track.write(silence, 0, count * Wire.AUDIO_CHANNELS, AudioTrack.WRITE_NON_BLOCKING)
            if (result <= 0) return
            written += result / Wire.AUDIO_CHANNELS
            remaining -= result / Wire.AUDIO_CHANNELS
        }
    }

    private fun writePacket(track: AudioTrack, packet: AudioFramePacket, outputFrames: Int) {
        val frames = packet.frameCount
        val count = frames * Wire.AUDIO_CHANNELS
        if (samples.size < count) samples = ShortArray(count)
        ByteBuffer.wrap(packet.data, packet.pcmOffset, frames * AudioFramePacket.BYTES_PER_FRAME)
            .order(ByteOrder.LITTLE_ENDIAN).asShortBuffer().get(samples, 0, count)
        val source = if (outputFrames == frames) {
            samples
        } else {
            if (resampled.size < outputFrames * Wire.AUDIO_CHANNELS) resampled = ShortArray(outputFrames * Wire.AUDIO_CHANNELS)
            PcmResampler.resample(samples, frames, Wire.AUDIO_CHANNELS, outputFrames, resampled)
            resampled
        }
        val result = track.write(source, 0, outputFrames * Wire.AUDIO_CHANNELS, AudioTrack.WRITE_NON_BLOCKING)
        if (result > 0) written += result / Wire.AUDIO_CHANNELS
    }

    companion object {
        private const val TAG = "SecondScreenAudio"
    }
}
