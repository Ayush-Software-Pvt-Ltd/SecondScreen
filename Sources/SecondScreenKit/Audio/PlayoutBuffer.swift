import CoreAudio
import Foundation
import os

/// Thread-safe ring buffer between the network (which pushes packets) and the audio output (which pulls frames in
/// real time). Pushes go through a PlayoutController, so the buffer holds just enough audio to absorb jitter.
public final class PlayoutBuffer: @unchecked Sendable {
    public struct Stats: Sendable, Equatable {
        public var queuedSeconds: Double
        public var targetSeconds: Double
        public var underruns: Int
        public var dropped: Int
    }

    public let channels: Int
    private let capacity: Int
    private let lock = OSAllocatedUnfairLock()
    // Lock-protected state.
    private var storage: [Float]
    private var readIndex = 0
    private var queued = 0
    private var controller: PlayoutController
    private var scratch: [Float]

    public init(targetSeconds: Double, channels: Int = AudioWireFormat.channels, sampleRate: Int = AudioWireFormat.sampleRate, capacitySeconds: Double = 1) {
        self.channels = channels
        capacity = Int(Double(sampleRate) * capacitySeconds)
        storage = [Float](repeating: 0, count: capacity * channels)
        scratch = [Float](repeating: 0, count: 8192 * channels)
        controller = PlayoutController(sampleRate: sampleRate, targetSeconds: targetSeconds)
    }

    /// Adds interleaved 16-bit samples (little endian, as on the wire).
    public func push(pcm: Data) {
        let frames = pcm.count / (channels * MemoryLayout<Int16>.size)
        guard frames > 0 else { return }
        // Apple silicon and Intel are little endian, like the wire format.
        var samples = [Int16](repeating: 0, count: frames * channels)
        _ = samples.withUnsafeMutableBytes { pcm.copyBytes(to: $0) }
        push(samples: samples)
    }

    public func push(samples: [Int16]) {
        let frames = samples.count / channels
        lock.withLockUnchecked {
            switch controller.decide(queued: queued, frames: frames) {
            case .drop:
                return
            case .prime(let silence):
                appendSilence(silence)
                appendResampled(samples, frames: frames)
            case .write(let outputFrames):
                appendResampled(samples, frames: outputFrames)
            }
        }
    }

    /// Fills `frames` frames into non-interleaved channel buffers; missing audio becomes silence.
    /// Called on the real-time audio thread: no allocation, one short lock.
    public func pull(into channelBuffers: UnsafeMutableAudioBufferListPointer, frames: Int) {
        lock.withLockUnchecked {
            let available = min(frames, queued)
            for frame in 0..<available {
                let base = ((readIndex + frame) % capacity) * channels
                for (channel, buffer) in channelBuffers.enumerated() {
                    let source = min(channel, channels - 1)
                    buffer.mData?.assumingMemoryBound(to: Float.self)[frame] = storage[base + source]
                }
            }
            for buffer in channelBuffers {
                guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                for frame in available..<frames { data[frame] = 0 }
            }
            readIndex = (readIndex + available) % capacity
            queued -= available
        }
    }

    /// Interleaved variant of `pull`, used by tests and the file sink.
    public func pull(interleaved output: inout [Float], frames: Int) {
        lock.withLockUnchecked {
            let available = min(frames, queued)
            for frame in 0..<available {
                let base = ((readIndex + frame) % capacity) * channels
                for channel in 0..<channels { output[frame * channels + channel] = storage[base + channel] }
            }
            for index in (available * channels)..<(frames * channels) { output[index] = 0 }
            readIndex = (readIndex + available) % capacity
            queued -= available
        }
    }

    public var stats: Stats {
        lock.withLockUnchecked {
            Stats(
                queuedSeconds: Double(queued) / Double(controller.sampleRate),
                targetSeconds: controller.targetSeconds,
                underruns: controller.underruns,
                dropped: controller.dropped
            )
        }
    }

    // MARK: - Lock held

    private func appendSilence(_ frames: Int) {
        let count = min(frames, capacity - queued)
        guard count > 0 else { return }
        for frame in 0..<count {
            let base = ((readIndex + queued + frame) % capacity) * channels
            for channel in 0..<channels { storage[base + channel] = 0 }
        }
        queued += count
    }

    private func appendResampled(_ samples: [Int16], frames outputFrames: Int) {
        if scratch.count < outputFrames * channels { scratch = [Float](repeating: 0, count: outputFrames * channels) }
        samples.withUnsafeBufferPointer { input in
            scratch.withUnsafeMutableBufferPointer { output in
                PCMResampler.resample(input, channels: channels, outputFrames: outputFrames, into: output)
            }
        }
        let count = min(outputFrames, capacity - queued)
        guard count > 0 else { return }
        for frame in 0..<count {
            let base = ((readIndex + queued + frame) % capacity) * channels
            for channel in 0..<channels { storage[base + channel] = scratch[frame * channels + channel] }
        }
        queued += count
    }
}
