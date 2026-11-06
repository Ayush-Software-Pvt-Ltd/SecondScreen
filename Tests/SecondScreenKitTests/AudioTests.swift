import Foundation
import Testing
@testable import SecondScreenKit

struct AudioProtocolTests {
    /// Shared with the Android ProtocolTest so both implementations agree on the layout.
    static let packetVector = "00000007" + "0102030405060708" + "0100" + "feff" + "2c01" + "0080"

    @Test func audioFramePacketMatchesCrossPlatformVector() throws {
        var pcm = Data()
        for sample: Int16 in [1, -2, 300, -32768] { withUnsafeBytes(of: sample.littleEndian) { pcm.append(contentsOf: $0) } }
        let packet = AudioFramePacket(streamId: 7, captureTimeNanos: 0x0102_0304_0506_0708, pcm: pcm)
        let bytes = packet.serialized()
        #expect(bytes.map { String(format: "%02x", $0) }.joined() == Self.packetVector)
        #expect(packet.frameCount == 2)
        #expect(try AudioFramePacket.parse(bytes) == packet)
        #expect(throws: WireError.self) { try AudioFramePacket.parse(bytes.dropLast()) }
    }

    @Test func displayInfoAdvertisesAudio() throws {
        let old = #"{"pixelWidth":3000,"pixelHeight":1920,"widthMillimeters":262,"heightMillimeters":168,"refreshRate":60,"codecs":["hevc"]}"#
        #expect(try JSONCoding.decode(DisplayInfoMessage.self, from: Data(old.utf8)).canPlayAudio == false)
        let new = #"{"pixelWidth":3000,"pixelHeight":1920,"widthMillimeters":262,"heightMillimeters":168,"refreshRate":60,"codecs":["hevc"],"audio":["pcm_s16le"]}"#
        #expect(try JSONCoding.decode(DisplayInfoMessage.self, from: Data(new.utf8)).canPlayAudio)
        let start = try JSONCoding.decode(AudioStartMessage.self, from: Data(#"{"streamId":3,"codec":"pcm_s16le","sampleRate":48000,"channels":2}"#.utf8))
        #expect(start == AudioStartMessage(streamId: 3))
    }
}

struct PCMResamplerTests {
    private func resample(_ input: [Int16], channels: Int = 1, to frames: Int) -> [Float] {
        var output = [Float](repeating: .nan, count: frames * channels)
        input.withUnsafeBufferPointer { source in
            output.withUnsafeMutableBufferPointer { PCMResampler.resample(source, channels: channels, outputFrames: frames, into: $0) }
        }
        return output
    }

    @Test func sameLengthIsExact() {
        let input: [Int16] = [0, 100, -200, 32767, -32768, 5]
        #expect(resample(input, to: input.count) == input.map { Float($0) / 32768 })
    }

    @Test func stretchingKeepsEndpointsAndShape() {
        let ramp = (0..<512).map { Int16($0 * 10) }
        for frames in [511, 513] {
            let output = resample(ramp, to: frames)
            #expect(output.first == 0)
            #expect(output.last == Float(5110) / 32768)
            // A linear ramp stays linear (to float precision) whatever the length.
            let step = output[1] - output[0]
            for index in 1..<output.count { #expect(abs(output[index] - output[index - 1] - step) < 1e-6) }
        }
    }

    @Test func interleavedChannelsStaySeparate() {
        // Left is constant, right alternates in sign: neither may leak into the other.
        let input: [Int16] = [1000, 0, 1000, 3000, 1000, 6000]
        let output = resample(input, channels: 2, to: 4)
        for frame in 0..<4 { #expect(output[frame * 2] == Float(1000) / 32768) }
        #expect(output[1] == 0)
        #expect(output[7] == Float(6000) / 32768)
    }
}

/// Simulates a host sending 512-frame packets on its clock and a display pulling 256-frame buffers on its own clock,
/// through the real PlayoutBuffer, and checks that playback neither starves nor drifts away from the target delay.
struct PlayoutSimulationTests {
    struct Result {
        var underruns: Int
        var dropped: Int
        /// Average queued audio over the last 10 simulated seconds.
        var settledQueuedMs: Double
        var targetMs: Double
        var underrunsInSecondHalf: Int
    }

    struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    func simulate(seconds: Double, targetMs: Double, hostPPM: Double = 0, displayPPM: Double = 0, jitterMs: Double = 0, stallAt: Double? = nil, stallMs: Double = 0, outputStartsAt: Double = 0, seed: UInt64 = 1) -> Result {
        let rate = 48_000.0
        let buffer = PlayoutBuffer(targetSeconds: targetMs / 1000)
        var random = SplitMix64(state: seed)
        let packetFrames = 512
        let pullFrames = 256
        let packetInterval = Double(packetFrames) / (rate * (1 + hostPPM / 1e6))
        let pullInterval = Double(pullFrames) / (rate * (1 + displayPPM / 1e6))
        let packet = [Int16](repeating: 1000, count: packetFrames * 2)
        var scratch = [Float](repeating: 0, count: pullFrames * 2)

        var nextPacket = 0
        var lastArrival = 0.0
        var nextPull = outputStartsAt
        var settledSum = 0.0
        var settledCount = 0
        var underrunsAtHalf: Int?
        while true {
            let nominal = Double(nextPacket) * packetInterval
            var arrival = nominal + Double.random(in: 0...max(jitterMs, 0.000_001), using: &random) / 1000
            if let stallAt, nominal >= stallAt, nominal < stallAt + stallMs / 1000 { arrival = stallAt + stallMs / 1000 }
            arrival = max(arrival, lastArrival) // TCP delivers in order
            if arrival > seconds && nextPull > seconds { break }
            if arrival <= nextPull {
                buffer.push(samples: packet)
                lastArrival = arrival
                nextPacket += 1
            } else {
                buffer.pull(interleaved: &scratch, frames: pullFrames)
                if nextPull > seconds / 2, underrunsAtHalf == nil { underrunsAtHalf = buffer.stats.underruns }
                if nextPull > seconds - 10 {
                    settledSum += buffer.stats.queuedSeconds * 1000
                    settledCount += 1
                }
                nextPull += pullInterval
            }
        }
        let stats = buffer.stats
        return Result(
            underruns: stats.underruns,
            dropped: stats.dropped,
            settledQueuedMs: settledSum / Double(max(settledCount, 1)),
            targetMs: stats.targetSeconds * 1000,
            underrunsInSecondHalf: stats.underruns - (underrunsAtHalf ?? 0)
        )
    }

    @Test func steadyStreamPlaysAtTheTargetDelay() {
        let result = simulate(seconds: 60, targetMs: 30)
        #expect(result.underruns == 0)
        #expect(result.dropped == 0)
        #expect(result.targetMs == 30)
        // The queue swings by one packet between arrivals; on average it sits half a packet below the target.
        #expect(abs(result.settledQueuedMs - (30 - 5.3)) < 4, "settled at \(result.settledQueuedMs) ms")
    }

    @Test(arguments: [300.0, -300.0])
    func clockDriftIsAbsorbedWithoutGlitches(ppm: Double) {
        // 300 ppm is far more than real crystals drift; over 3 minutes that is 54 ms of drift to absorb.
        let result = simulate(seconds: 180, targetMs: 30, hostPPM: ppm)
        #expect(result.underruns == 0, "drift \(ppm) ppm")
        #expect(result.dropped == 0, "drift \(ppm) ppm")
        // Under drift the level rests at the edge of the controller's 2 ms tolerance band, and the phase between packet
        // arrivals and output pulls rotates slowly, which moves a 10-second average by up to half a packet.
        #expect(abs(result.settledQueuedMs - (30 - 5.3)) < 6, "drift \(ppm) ppm settled at \(result.settledQueuedMs) ms")
    }

    @Test func jitteryPathSettlesOnALargerCushion() {
        let result = simulate(seconds: 120, targetMs: 30, jitterMs: 45, seed: 7)
        #expect(result.underruns > 0) // 30 ms cannot absorb 45 ms of jitter at first
        #expect(result.targetMs > 30 && result.targetMs <= 200)
        #expect(result.underrunsInSecondHalf <= 1, "still starving: \(result)")
    }

    @Test func audioArrivingBeforeTheOutputStartsIsSkipped() {
        // The output device can take a moment to start; what queued up meanwhile must not become permanent delay.
        let result = simulate(seconds: 20, targetMs: 30, outputStartsAt: 0.25)
        #expect(result.underruns == 0)
        #expect(result.dropped > 0)
        #expect(abs(result.settledQueuedMs - (30 - 5.3)) < 4, "settled at \(result.settledQueuedMs) ms")
    }

    @Test func stallDoesNotLeaveALastingDelay() {
        let result = simulate(seconds: 30, targetMs: 30, stallAt: 10, stallMs: 400)
        #expect(result.underruns == 1)
        #expect(result.dropped > 0) // the late burst is mostly discarded instead of played 400 ms late
        #expect(result.settledQueuedMs < result.targetMs + 5, "settled at \(result.settledQueuedMs) ms, target \(result.targetMs)")
    }
}
