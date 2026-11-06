import Foundation

/// Estimates the offset between the local and remote monotonic clocks from ping/pong round trips
/// (NTP style), keeping the sample with the smallest round trip from the recent window.
public struct ClockSync: Sendable {
    public struct Sample: Sendable {
        public let rttNanos: UInt64
        /// remoteClock - localClock
        public let offsetNanos: Int64
        public let takenAt: UInt64
    }

    private var samples: [Sample] = []
    private let window: UInt64 = 20_000_000_000

    public init() {}

    public mutating func add(pingSentAt t0: UInt64, remoteRespondedAt t1: UInt64, receivedAt t2: UInt64) {
        guard t2 >= t0 else { return }
        let rtt = t2 - t0
        let midpoint = Int64(bitPattern: t0 / 2 + t2 / 2)
        let offset = Int64(bitPattern: t1) &- midpoint
        samples.append(Sample(rttNanos: rtt, offsetNanos: offset, takenAt: t2))
        samples.removeAll { t2 - $0.takenAt > window }
    }

    public var best: Sample? { samples.min { $0.rttNanos < $1.rttNanos } }

    public var offsetNanos: Int64? { best?.offsetNanos }

    /// Most recent round trip in milliseconds.
    public var latestRTTMilliseconds: Double? {
        samples.last.map { Double($0.rttNanos) / 1_000_000 }
    }

    /// Converts a remote timestamp to the local clock.
    public func localTime(fromRemote remote: UInt64) -> UInt64? {
        guard let offset = offsetNanos else { return nil }
        return UInt64(bitPattern: Int64(bitPattern: remote) &- offset)
    }
}
