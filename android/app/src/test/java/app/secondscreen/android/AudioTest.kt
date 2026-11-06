package app.secondscreen.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import kotlin.math.abs
import kotlin.random.Random

class AudioTest {
    /** Same bytes as the Swift AudioProtocolTests.packetVector. */
    @Test
    fun parsesAudioFramePacketVector() {
        val hex = "00000007" + "0102030405060708" + "0100" + "feff" + "2c01" + "0080"
        val bytes = hex.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
        val packet = AudioFramePacket.parse(bytes)
        assertEquals(7L, packet.streamId)
        assertEquals(0x0102030405060708L, packet.captureTimeNanos)
        assertEquals(2, packet.frameCount)
        val samples = ShortArray(4)
        java.nio.ByteBuffer.wrap(packet.data, packet.pcmOffset, 8).order(java.nio.ByteOrder.LITTLE_ENDIAN).asShortBuffer().get(samples)
        assertEquals(listOf<Short>(1, -2, 300, -32768), samples.toList())
    }

    @Test
    fun readerAcceptsAudioMessages() {
        val output = ByteArrayOutputStream()
        val writer = MessageWriter(output)
        writer.write(Wire.AUDIO_START, """{"streamId":3,"codec":"pcm_s16le","sampleRate":48000,"channels":2}""".toByteArray())
        writer.write(Wire.AUDIO_FRAME, ByteArray(12 + 8))
        writer.write(Wire.AUDIO_STOP, """{"streamId":3}""".toByteArray())
        val reader = MessageReader(ByteArrayInputStream(output.toByteArray()))
        val start = reader.read()
        assertEquals(Wire.AUDIO_START, start.type)
        assertTrue(AudioConfig.parse(org.json.JSONObject(String(start.payload))).isSupported)
        assertEquals(2, AudioFramePacket.parse(reader.read().payload).frameCount)
        assertEquals(Wire.AUDIO_STOP, reader.read().type)
    }

    @Test
    fun resamplerKeepsEndpointsAndChannels() {
        val input = ShortArray(512 * 2) { index -> if (index % 2 == 0) 1000 else ((index / 2) * 10).toShort() }
        for (frames in intArrayOf(511, 512, 513)) {
            val output = ShortArray(frames * 2)
            PcmResampler.resample(input, 512, 2, frames, output)
            assertEquals(1000.toShort(), output[0])
            assertEquals(0.toShort(), output[1])
            assertEquals(5110.toShort(), output[frames * 2 - 1])
            for (frame in 0 until frames) assertEquals(1000.toShort(), output[frame * 2])
        }
    }

    // Same scenarios as the Swift PlayoutSimulationTests, on a model of the output buffer.
    private data class Result(val underruns: Int, val dropped: Int, val settledMs: Double, val targetMs: Double, val underrunsInSecondHalf: Int)

    private fun simulate(seconds: Double, targetMs: Double, hostPpm: Double = 0.0, jitterMs: Double = 0.0, stallAt: Double? = null, stallMs: Double = 0.0, seed: Int = 1): Result {
        val rate = 48_000.0
        val controller = PlayoutController(targetSeconds = targetMs / 1000)
        val random = Random(seed)
        val packetInterval = 512 / (rate * (1 + hostPpm / 1e6))
        val pullInterval = 256 / rate
        var queued = 0
        var nextPacket = 0
        var lastArrival = 0.0
        var nextPull = 0.0
        var settledSum = 0.0
        var settledCount = 0
        var underrunsAtHalf = -1
        while (true) {
            val nominal = nextPacket * packetInterval
            var arrival = nominal + random.nextDouble() * jitterMs / 1000
            if (stallAt != null && nominal >= stallAt && nominal < stallAt + stallMs / 1000) arrival = stallAt + stallMs / 1000
            arrival = maxOf(arrival, lastArrival)
            if (arrival > seconds && nextPull > seconds) break
            if (arrival <= nextPull) {
                when (val action = controller.decide(queued, 512)) {
                    PlayoutController.Action.Drop -> Unit
                    is PlayoutController.Action.Prime -> queued += action.silence + 512
                    is PlayoutController.Action.Write -> queued += action.frames
                }
                lastArrival = arrival
                nextPacket++
            } else {
                queued = maxOf(0, queued - 256)
                if (nextPull > seconds / 2 && underrunsAtHalf < 0) underrunsAtHalf = controller.underruns
                if (nextPull > seconds - 10) {
                    settledSum += queued * 1000.0 / rate
                    settledCount++
                }
                nextPull += pullInterval
            }
        }
        return Result(controller.underruns, controller.dropped, settledSum / maxOf(settledCount, 1), controller.targetSeconds * 1000,
            controller.underruns - maxOf(underrunsAtHalf, 0))
    }

    @Test
    fun steadyStreamPlaysAtTheTargetDelay() {
        val result = simulate(60.0, 30.0)
        assertEquals(0, result.underruns)
        assertEquals(0, result.dropped)
        assertTrue("settled at ${result.settledMs}", abs(result.settledMs - (30 - 5.3)) < 4)
    }

    @Test
    fun clockDriftIsAbsorbedWithoutGlitches() {
        for (ppm in doubleArrayOf(300.0, -300.0)) {
            val result = simulate(180.0, 30.0, hostPpm = ppm)
            assertEquals("drift $ppm", 0, result.underruns)
            assertEquals("drift $ppm", 0, result.dropped)
            assertTrue("drift $ppm settled at ${result.settledMs}", abs(result.settledMs - (30 - 5.3)) < 6)
        }
    }

    @Test
    fun jitteryPathSettlesOnALargerCushion() {
        val result = simulate(120.0, 30.0, jitterMs = 45.0, seed = 7)
        assertTrue(result.underruns > 0)
        assertTrue(result.targetMs > 30 && result.targetMs <= 200)
        assertTrue("still starving: $result", result.underrunsInSecondHalf <= 1)
    }

    @Test
    fun stallDoesNotLeaveALastingDelay() {
        val result = simulate(30.0, 30.0, stallAt = 10.0, stallMs = 400.0)
        assertEquals(1, result.underruns)
        assertTrue(result.dropped > 0)
        assertTrue("settled at ${result.settledMs}, target ${result.targetMs}", result.settledMs < result.targetMs + 5)
    }
}
