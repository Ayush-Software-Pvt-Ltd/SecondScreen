import Foundation

/// Decides how each arriving audio packet goes into a display's playout buffer.
///
/// The host captures audio on its own clock and the display plays it on another, while the network delivers packets
/// in bursts. The controller keeps the amount of queued audio near a target that is just large enough to ride out
/// the observed jitter:
///
/// - On start, and after the buffer ran dry, it primes the buffer with silence up to the target (and raises the target
///   after a dry run, so a jittery path settles on a larger cushion).
/// - Clock drift is absorbed by stretching or squeezing a packet by one frame (about 0.2 %, inaudible) while the
///   smoothed level is off target.
/// - After a stall, the burst of late packets would leave a long delay. Packets that overfill the buffer are dropped
///   at once, and a smaller excess is skipped in one step once the level has stayed above target for a whole second
///   (jitter makes the level dip, a backlog does not).
///
/// The Kotlin twin in the Android app (`PlayoutController.kt`) must make the same decisions.
public struct PlayoutController: Sendable {
    public enum Action: Equatable, Sendable {
        /// Write `silence` frames of silence, then the packet unchanged.
        case prime(silence: Int)
        /// Write the packet resampled to `frames` frames (equal to, one more or one fewer than it has).
        case write(frames: Int)
        /// Discard the packet.
        case drop
    }

    public let sampleRate: Int
    public let minimumTarget: Int
    public let maximumTarget: Int
    public private(set) var target: Int
    public private(set) var underruns = 0
    public private(set) var dropped = 0

    private var started = false
    private var smoothed = 0.0
    private var framesSinceUnderrun = 0
    private var windowFrames = 0
    private var windowMinimum = Int.max
    private var pendingDrop = 0

    static let smoothing = 0.02
    static let toleranceSeconds = 0.002
    static let raiseSeconds = 0.010
    static let lowerSeconds = 0.005
    static let lowerAfterSeconds = 20.0
    static let minimumOverflowSeconds = 0.060
    static let backlogSeconds = 0.015
    static let backlogKeepSeconds = 0.005

    /// - Parameter targetSeconds: starting (and lowest) amount of queued audio, e.g. 0.03 on a cable, 0.05 on Wi-Fi.
    public init(sampleRate: Int = AudioWireFormat.sampleRate, targetSeconds: Double, maximumSeconds: Double = 0.2) {
        self.sampleRate = sampleRate
        minimumTarget = Int(Double(sampleRate) * targetSeconds)
        maximumTarget = max(minimumTarget, Int(Double(sampleRate) * maximumSeconds))
        target = minimumTarget
    }

    /// - Parameters:
    ///   - queued: frames waiting to be played right before this packet is added (0 means the output ran dry).
    ///   - frames: frames in the arriving packet.
    public mutating func decide(queued: Int, frames: Int) -> Action {
        guard frames > 0 else { return .drop }
        if !started || queued <= 0 {
            if started {
                underruns += 1
                target = min(target + seconds(Self.raiseSeconds), maximumTarget)
            }
            started = true
            framesSinceUnderrun = 0
            smoothed = Double(target)
            windowFrames = 0
            windowMinimum = Int.max
            pendingDrop = 0
            return .prime(silence: max(0, target - frames))
        }

        framesSinceUnderrun += frames
        if framesSinceUnderrun >= seconds(Self.lowerAfterSeconds), target > minimumTarget {
            target = max(minimumTarget, target - seconds(Self.lowerSeconds))
            framesSinceUnderrun = 0
        }

        let level = queued + frames
        if level > target + max(target, seconds(Self.minimumOverflowSeconds)) {
            dropped += 1
            return .drop
        }

        // Right before a packet arrives, a steady stream has `target - frames` queued; a whole second above that is a
        // backlog to skip, not jitter.
        windowMinimum = min(windowMinimum, queued)
        windowFrames += frames
        if windowFrames >= sampleRate {
            let excess = windowMinimum - (target - frames)
            if excess > seconds(Self.backlogSeconds) { pendingDrop = excess - seconds(Self.backlogKeepSeconds) }
            windowFrames = 0
            windowMinimum = Int.max
        }
        if pendingDrop * 2 >= frames {
            pendingDrop = max(0, pendingDrop - frames)
            dropped += 1
            smoothed -= Double(frames)
            return .drop
        }

        smoothed += Self.smoothing * (Double(level) - smoothed)
        let tolerance = Double(seconds(Self.toleranceSeconds))
        if frames > 2, smoothed > Double(target) + tolerance { return .write(frames: frames - 1) }
        if smoothed < Double(target) - tolerance { return .write(frames: frames + 1) }
        return .write(frames: frames)
    }

    public var targetSeconds: Double { Double(target) / Double(sampleRate) }

    private func seconds(_ value: Double) -> Int { Int(Double(sampleRate) * value) }
}

public enum PCMResampler {
    /// Linear-interpolation resampling of interleaved samples from `input.count / channels` to `outputFrames` frames.
    /// The first and last frames are kept exactly, so consecutive packets join without a step.
    public static func resample(_ input: UnsafeBufferPointer<Int16>, channels: Int, outputFrames: Int, into output: UnsafeMutableBufferPointer<Float>) {
        let inputFrames = input.count / channels
        precondition(output.count >= outputFrames * channels)
        guard inputFrames > 1, outputFrames > 1 else {
            for index in 0..<min(output.count, input.count) { output[index] = Float(input[index]) / 32768 }
            return
        }
        let step = Double(inputFrames - 1) / Double(outputFrames - 1)
        for frame in 0..<outputFrames {
            let position = Double(frame) * step
            let lower = min(Int(position), inputFrames - 1)
            let upper = min(lower + 1, inputFrames - 1)
            let fraction = Float(position - Double(lower))
            for channel in 0..<channels {
                let a = Float(input[lower * channels + channel])
                let b = Float(input[upper * channels + channel])
                output[frame * channels + channel] = (a + (b - a) * fraction) / 32768
            }
        }
    }
}
