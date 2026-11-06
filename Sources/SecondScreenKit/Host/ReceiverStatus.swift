import Foundation

/// Snapshot of one receiving device, published to the UI about once per second.
public struct ReceiverStatus: Identifiable, Sendable, Equatable {
    public enum Phase: String, Sendable {
        case connecting
        case pairing
        case awaitingApproval
        case starting
        case streaming
        case reconnecting
        case failed
    }

    public var id: String
    public var name: String
    public var platform: String
    public var model: String
    public var phase: Phase
    public var link: LinkKind?
    public var standbyLinks: [LinkKind] = []
    public var streamWidth: Int?
    public var streamHeight: Int?
    public var codec: VideoCodec?
    public var fps: Double = 0
    /// The screen barely changed in the last second (so a low frame rate is expected, not a problem).
    public var isIdle = false
    public var bitrateMbps: Double = 0
    public var targetBitrateMbps: Double = 0
    public var latencyMs: Double?
    public var rttMs: Double?
    public var batteryPercent: Int?
    public var charging: Bool?
    public var chargingWatts: Double?
    public var message: String?
    /// CGDirectDisplayID of the virtual display, once created.
    public var displayID: UInt32?
    /// The receiver's app can play sound (older versions cannot).
    public var supportsAudio = false
    /// This Mac's sound is currently being sent to the receiver.
    public var playsSound = false

    public var isAndroid: Bool { platform == "android" }

    public init(id: String, name: String, platform: String, model: String, phase: Phase) {
        self.id = id
        self.name = name
        self.platform = platform
        self.model = model
        self.phase = phase
    }
}
