package app.secondscreen.android

import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Decides how each arriving audio packet goes into the playout buffer: the Kotlin twin of the Mac's
 * PlayoutController.swift, and it must make the same decisions.
 *
 * The Mac captures audio on its own clock and the tablet plays it on another, while the network delivers packets in
 * bursts. The controller keeps the queued audio near a target that is just large enough to ride out the jitter:
 * - On start, and after the buffer ran dry, it primes the buffer with silence up to the target (raising the target
 *   after a dry run, so a jittery path settles on a larger cushion).
 * - Clock drift is absorbed by stretching or squeezing a packet by one frame (about 0.2 %, inaudible).
 * - After a stall, packets that overfill the buffer are dropped at once, and a smaller backlog is skipped in one step
 *   once the level has stayed above target for a whole second (jitter makes the level dip, a backlog does not).
 */
class PlayoutController(val sampleRate: Int = Wire.AUDIO_SAMPLE_RATE, targetSeconds: Double, maximumSeconds: Double = 0.2) {
    sealed interface Action {
        /** Write [silence] frames of silence, then the packet unchanged. */
        data class Prime(val silence: Int) : Action
        /** Write the packet resampled to [frames] frames. */
        data class Write(val frames: Int) : Action
        data object Drop : Action
    }

    val minimumTarget = (sampleRate * targetSeconds).toInt()
    val maximumTarget = max(minimumTarget, (sampleRate * maximumSeconds).toInt())
    var target = minimumTarget
        private set
    var underruns = 0
        private set
    var dropped = 0
        private set

    private var started = false
    private var smoothed = 0.0
    private var framesSinceUnderrun = 0
    private var windowFrames = 0
    private var windowMinimum = Int.MAX_VALUE
    private var pendingDrop = 0

    val targetSeconds: Double get() = target.toDouble() / sampleRate

    /**
     * @param queued frames waiting to be played right before this packet is added (0: the output ran dry).
     * @param frames frames in the arriving packet.
     */
    fun decide(queued: Int, frames: Int): Action {
        if (frames <= 0) return Action.Drop
        if (!started || queued <= 0) {
            if (started) {
                underruns++
                target = min(target + seconds(RAISE_SECONDS), maximumTarget)
            }
            started = true
            framesSinceUnderrun = 0
            smoothed = target.toDouble()
            windowFrames = 0
            windowMinimum = Int.MAX_VALUE
            pendingDrop = 0
            return Action.Prime(max(0, target - frames))
        }

        framesSinceUnderrun += frames
        if (framesSinceUnderrun >= seconds(LOWER_AFTER_SECONDS) && target > minimumTarget) {
            target = max(minimumTarget, target - seconds(LOWER_SECONDS))
            framesSinceUnderrun = 0
        }

        val level = queued + frames
        if (level > target + max(target, seconds(MINIMUM_OVERFLOW_SECONDS))) {
            dropped++
            return Action.Drop
        }

        // Right before a packet arrives, a steady stream has `target - frames` queued; a whole second above that is a
        // backlog to skip, not jitter.
        windowMinimum = min(windowMinimum, queued)
        windowFrames += frames
        if (windowFrames >= sampleRate) {
            val excess = windowMinimum - (target - frames)
            if (excess > seconds(BACKLOG_SECONDS)) pendingDrop = excess - seconds(BACKLOG_KEEP_SECONDS)
            windowFrames = 0
            windowMinimum = Int.MAX_VALUE
        }
        if (pendingDrop * 2 >= frames) {
            pendingDrop = max(0, pendingDrop - frames)
            dropped++
            smoothed -= frames
            return Action.Drop
        }

        smoothed += SMOOTHING * (level - smoothed)
        val tolerance = seconds(TOLERANCE_SECONDS).toDouble()
        if (frames > 2 && smoothed > target + tolerance) return Action.Write(frames - 1)
        if (smoothed < target - tolerance) return Action.Write(frames + 1)
        return Action.Write(frames)
    }

    private fun seconds(value: Double) = (sampleRate * value).toInt()

    companion object {
        const val SMOOTHING = 0.02
        const val TOLERANCE_SECONDS = 0.002
        const val RAISE_SECONDS = 0.010
        const val LOWER_SECONDS = 0.005
        const val LOWER_AFTER_SECONDS = 20.0
        const val MINIMUM_OVERFLOW_SECONDS = 0.060
        const val BACKLOG_SECONDS = 0.015
        const val BACKLOG_KEEP_SECONDS = 0.005
    }
}

object PcmResampler {
    /**
     * Linear-interpolation resampling of interleaved 16-bit samples from [inputFrames] to [outputFrames] frames.
     * The first and last frames are kept exactly, so consecutive packets join without a step.
     */
    fun resample(input: ShortArray, inputFrames: Int, channels: Int, outputFrames: Int, output: ShortArray) {
        require(output.size >= outputFrames * channels)
        if (inputFrames <= 1 || outputFrames <= 1) {
            System.arraycopy(input, 0, output, 0, min(inputFrames, outputFrames) * channels)
            return
        }
        val step = (inputFrames - 1).toDouble() / (outputFrames - 1)
        for (frame in 0 until outputFrames) {
            val position = frame * step
            val lower = min(position.toInt(), inputFrames - 1)
            val upper = min(lower + 1, inputFrames - 1)
            val fraction = position - lower
            for (channel in 0 until channels) {
                val a = input[lower * channels + channel].toDouble()
                val b = input[upper * channels + channel].toDouble()
                output[frame * channels + channel] = (a + (b - a) * fraction).roundToInt().coerceIn(-32768, 32767).toShort()
            }
        }
    }
}
