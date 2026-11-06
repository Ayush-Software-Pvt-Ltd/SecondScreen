import Foundation

/// User-selectable trade-off between sharpness and latency.
public enum QualityPreset: String, CaseIterable, Codable, Sendable, Identifiable {
    case balanced
    case sharp
    case fast

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .balanced: "Balanced"
        case .sharp: "Sharpest"
        case .fast: "Fastest"
        }
    }

    public var subtitle: String {
        switch self {
        case .balanced: "Crisp text and smooth video"
        case .sharp: "Highest quality, a little more latency"
        case .fast: "Lowest latency, softer during motion"
        }
    }

    /// Frames encoded but not yet acknowledged by the receiver. Bounds glass-to-glass latency.
    public var maxFramesInFlight: Int {
        switch self {
        case .balanced: 3
        case .sharp: 4
        case .fast: 2
        }
    }

    /// Bits per pixel per frame at the bitrate ceiling.
    var bitsPerPixel: Double {
        switch self {
        case .balanced: 0.20
        case .sharp: 0.30
        case .fast: 0.12
        }
    }

    public func bitrateRange(link: LinkKind, width: Int, height: Int, fps: Int) -> ClosedRange<Int> {
        let content = Int(Double(width * height * fps) * bitsPerPixel)
        let linkCeiling: Int
        switch link {
        case .loopback, .thunderbolt, .ethernet: linkCeiling = 200_000_000
        case .usb: linkCeiling = 120_000_000
        case .wifi, .other: linkCeiling = 60_000_000
        }
        let ceiling = max(min(content, linkCeiling), 8_000_000)
        return 6_000_000...ceiling
    }

    public func initialBitrate(link: LinkKind, width: Int, height: Int, fps: Int) -> Int {
        let range = bitrateRange(link: link, width: width, height: height, fps: fps)
        // Wi-Fi starts lower and probes upwards; cables start at the ceiling.
        let start = link.isCable || link == .loopback ? range.upperBound : Int(Double(range.upperBound) * 0.6)
        return max(range.lowerBound, start)
    }
}

/// Limits the number of frames in flight; frames captured while the window is full are not encoded
/// (the newest capture is encoded as soon as the window opens, so the final screen state always arrives).
public struct FlowController: Sendable {
    public var maxInFlight: Int
    private var inFlight: [UInt64: UInt64] = [:]

    public init(maxInFlight: Int) {
        self.maxInFlight = maxInFlight
    }

    public var count: Int { inFlight.count }
    public var canSubmit: Bool { inFlight.count < maxInFlight }

    public mutating func didSubmit(frameId: UInt64, at time: UInt64) {
        inFlight[frameId] = time
    }

    /// Returns the time from submission to acknowledgement in nanoseconds.
    /// Acknowledging a frame also retires older frames (the receiver processes frames in order).
    @discardableResult
    public mutating func didAcknowledge(frameId: UInt64, at time: UInt64) -> UInt64? {
        let submitted = inFlight[frameId]
        inFlight = inFlight.filter { $0.key > frameId }
        return submitted.map { time >= $0 ? time - $0 : 0 }
    }

    /// Drops frames that were never acknowledged (for example sent on a connection that died).
    public mutating func expire(olderThan age: UInt64, now: UInt64) {
        inFlight = inFlight.filter { now - $0.value < age }
    }

    public mutating func reset() {
        inFlight.removeAll()
    }
}

/// Additive-increase / multiplicative-decrease bitrate adaptation, evaluated about once per second.
public struct BitrateController: Sendable {
    public private(set) var bitrate: Int
    public private(set) var range: ClosedRange<Int>
    private var cleanIntervals = 0
    private var holdIntervals = 0

    public init(initial: Int, range: ClosedRange<Int>) {
        self.range = range
        self.bitrate = min(max(initial, range.lowerBound), range.upperBound)
    }

    public mutating func updateRange(_ newRange: ClosedRange<Int>) {
        range = newRange
        bitrate = min(max(bitrate, newRange.lowerBound), newRange.upperBound)
    }

    /// - Parameters:
    ///   - congested: frames had to be skipped because the window was full, or acknowledgements slowed down markedly.
    /// - Returns: the new bitrate when it changed.
    public mutating func evaluate(congested: Bool) -> Int? {
        let previous = bitrate
        if congested {
            bitrate = max(range.lowerBound, Int(Double(bitrate) * 0.75))
            cleanIntervals = 0
            holdIntervals = 2
        } else if holdIntervals > 0 {
            holdIntervals -= 1
        } else {
            cleanIntervals += 1
            if cleanIntervals >= 3, bitrate < range.upperBound {
                bitrate = min(range.upperBound, Int(Double(bitrate) * 1.1))
            }
        }
        return bitrate != previous ? bitrate : nil
    }
}
