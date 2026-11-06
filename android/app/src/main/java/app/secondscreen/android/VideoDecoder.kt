package app.secondscreen.android

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Process
import android.view.Surface
import java.nio.ByteBuffer

/**
 * Hardware MediaCodec decoder rendering straight to a Surface, configured for the lowest latency the device offers.
 * All codec work happens on a dedicated high-priority thread; `submit` may be called from any thread.
 */
class VideoDecoder(
    private val surface: Surface,
    private val config: StreamConfig,
    private val listener: Listener,
) {
    interface Listener {
        /** The frame was decoded and handed to the display; the Mac counts this as acknowledged. */
        fun onFrameDecoded(frameId: Long)

        /** The decoder's buffer size and where the picture sits in it (buffers are aligned, the picture is cropped). */
        fun onBufferGeometry(width: Int, height: Int, cropLeft: Int, cropTop: Int)

        fun onKeyframeNeeded(reason: String)
    }

    private val thread = HandlerThread("SecondScreen decoder", Process.THREAD_PRIORITY_URGENT_DISPLAY).apply { start() }
    private val handler = Handler(thread.looper)
    private val decoderInfo = DeviceProfile.decoder(config.codec)
    private var codec: MediaCodec? = null
    private var configuredSets: List<ByteArray> = emptyList()
    private val pending = ArrayDeque<VideoFramePacket>()
    private val freeInputs = ArrayDeque<Int>()
    private var waitingForKeyframe = true
    @Volatile private var released = false

    fun submit(packet: VideoFramePacket) {
        handler.post { enqueue(packet) }
    }

    fun release(wait: Boolean = false) {
        released = true
        val done = java.util.concurrent.CountDownLatch(1)
        handler.post {
            releaseCodec()
            thread.quitSafely()
            done.countDown()
        }
        if (wait) done.await(1, java.util.concurrent.TimeUnit.SECONDS)
    }

    private fun enqueue(packet: VideoFramePacket) {
        if (released) return
        if (packet.isKeyframe) {
            if (packet.parameterSets.isEmpty()) {
                listener.onKeyframeNeeded("keyframe without parameter sets")
                return
            }
            if (codec == null || !sameSets(packet.parameterSets, configuredSets)) {
                if (!configure(packet.parameterSets)) return
            }
            waitingForKeyframe = false
            pending.clear()
        } else if (waitingForKeyframe) {
            return
        }
        pending.addLast(packet)
        if (pending.size > 6) {
            // The decoder fell behind; start over from a fresh keyframe rather than adding latency.
            AppLog.w(TAG, "Decoder backlog of ${pending.size} frames; requesting a keyframe")
            pending.clear()
            waitingForKeyframe = true
            listener.onKeyframeNeeded("decoder backlog")
            return
        }
        feed()
    }

    private fun sameSets(a: List<ByteArray>, b: List<ByteArray>) = a.size == b.size && a.indices.all { a[it].contentEquals(b[it]) }

    private fun configure(sets: List<ByteArray>): Boolean {
        releaseCodec()
        val info = decoderInfo
        try {
            val created = if (info != null) MediaCodec.createByCodecName(info.name) else MediaCodec.createDecoderByType(config.mimeType)
            val format = MediaFormat.createVideoFormat(config.mimeType, config.width, config.height)
            if (config.codec == "hevc") {
                format.setByteBuffer("csd-0", ByteBuffer.wrap(NalUnits.annexB(sets)))
            } else {
                format.setByteBuffer("csd-0", ByteBuffer.wrap(NalUnits.annexB(sets.filter { (it[0].toInt() and 0x1F) == 7 })))
                format.setByteBuffer("csd-1", ByteBuffer.wrap(NalUnits.annexB(sets.filter { (it[0].toInt() and 0x1F) == 8 })))
            }
            val lowLatency = info != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && DeviceProfile.supportsLowLatency(info)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                // Request it even when not advertised; decoders ignore keys they do not support.
                format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            }
            format.setInteger(MediaFormat.KEY_PRIORITY, 0) // real time
            format.setInteger(MediaFormat.KEY_OPERATING_RATE, Short.MAX_VALUE.toInt()) // run the decoder at full clock
            format.setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT709)
            format.setInteger(MediaFormat.KEY_COLOR_RANGE, if (config.fullRange) MediaFormat.COLOR_RANGE_FULL else MediaFormat.COLOR_RANGE_LIMITED)
            val name = info?.name ?: created.name
            if (name.startsWith("c2.qti") || name.startsWith("OMX.qcom")) {
                // Qualcomm: output frames in decode order without waiting for reordering.
                format.setInteger("vendor.qti-ext-dec-low-latency.enable", 1)
                format.setInteger("vendor.qti-ext-dec-picture-order.enable", 1)
            }
            created.setCallback(callback, handler)
            created.configure(format, surface, null, 0)
            created.start()
            codec = created
            configuredSets = sets
            freeInputs.clear()
            AppLog.i(TAG, "Decoder $name configured for ${config.codec} ${config.width}x${config.height} (advertises low-latency mode: $lowLatency)")
            return true
        } catch (error: Exception) {
            AppLog.e(TAG, "Could not configure decoder", error)
            releaseCodec()
            listener.onKeyframeNeeded("decoder configuration failed")
            return false
        }
    }

    private fun feed() {
        val codec = codec ?: return
        while (pending.isNotEmpty() && freeInputs.isNotEmpty()) {
            val index = freeInputs.removeFirst()
            val packet = pending.removeFirst()
            try {
                val buffer = codec.getInputBuffer(index) ?: continue
                NalUnits.toAnnexBInPlace(packet.nalData, packet.nalOffset)
                if (buffer.capacity() < packet.nalLength) {
                    AppLog.e(TAG, "Frame of ${packet.nalLength} bytes exceeds input buffer ${buffer.capacity()}")
                    codec.queueInputBuffer(index, 0, 0, packet.frameId, 0)
                    waitingForKeyframe = true
                    listener.onKeyframeNeeded("frame too large")
                    return
                }
                buffer.clear()
                buffer.put(packet.nalData, packet.nalOffset, packet.nalLength)
                val flags = if (packet.isKeyframe) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                // The presentation timestamp carries the frame id so outputs can be matched to inputs.
                codec.queueInputBuffer(index, 0, packet.nalLength, packet.frameId, flags)
            } catch (error: Exception) {
                AppLog.e(TAG, "Queueing input failed", error)
                waitingForKeyframe = true
                listener.onKeyframeNeeded("input error")
                return
            }
        }
    }

    private val callback = object : MediaCodec.Callback() {
        override fun onInputBufferAvailable(codec: MediaCodec, index: Int) {
            if (codec !== this@VideoDecoder.codec) return
            freeInputs.addLast(index)
            feed()
        }

        override fun onOutputBufferAvailable(codec: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
            if (codec !== this@VideoDecoder.codec) return
            try {
                // Render as soon as possible; the compositor shows it at the next vsync.
                codec.releaseOutputBuffer(index, info.size > 0)
            } catch (error: IllegalStateException) {
                return
            }
            if (info.size > 0) listener.onFrameDecoded(info.presentationTimeUs)
        }

        override fun onError(codec: MediaCodec, error: MediaCodec.CodecException) {
            if (codec !== this@VideoDecoder.codec) return
            AppLog.e(TAG, "Codec error (recoverable=${error.isRecoverable}, transient=${error.isTransient})", error)
            releaseCodec()
            waitingForKeyframe = true
            listener.onKeyframeNeeded("codec error")
        }

        override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) {
            val width = format.getInteger(MediaFormat.KEY_WIDTH)
            val height = format.getInteger(MediaFormat.KEY_HEIGHT)
            val cropLeft = if (format.containsKey("crop-left")) format.getInteger("crop-left") else 0
            val cropTop = if (format.containsKey("crop-top")) format.getInteger("crop-top") else 0
            AppLog.i(TAG, "Decoder buffers ${width}x$height, picture at $cropLeft,$cropTop")
            listener.onBufferGeometry(width, height, cropLeft, cropTop)
        }
    }

    private fun releaseCodec() {
        val current = codec ?: return
        codec = null
        configuredSets = emptyList()
        freeInputs.clear()
        runCatching { current.stop() }
        runCatching { current.release() }
    }

    companion object {
        private const val TAG = "SecondScreenDecoder"
    }
}
