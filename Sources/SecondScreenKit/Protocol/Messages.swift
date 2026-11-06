import Foundation

// JSON control messages. Field names are part of the wire protocol (see docs/PROTOCOL.md).

public enum PeerRole: String, Codable, Sendable {
    case host
    case display
}

public struct HelloMessage: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var appVersion: String
    public var deviceId: String
    public var name: String
    public var model: String
    public var platform: String
    public var role: PeerRole
    /// Android: a fresh token for every HELLO the tablet sends.
    public var session: String?
    /// Host: the tablet session this greeting answers; absent when the host greets on its own (a new connection).
    public var replyTo: String?
    /// Base64 X25519 static public key, sent over USB so both sides can recognize each other later on Wi-Fi.
    public var publicKey: String?

    public init(protocolVersion: Int = WireProtocol.version, appVersion: String, deviceId: String, name: String, model: String, platform: String, role: PeerRole, session: String? = nil, replyTo: String? = nil, publicKey: String? = nil) {
        self.protocolVersion = protocolVersion
        self.appVersion = appVersion
        self.deviceId = deviceId
        self.name = name
        self.model = model
        self.platform = platform
        self.role = role
        self.session = session
        self.replyTo = replyTo
        self.publicKey = publicKey
    }
}

public struct PairMessage: Codable, Sendable, Equatable {
    public enum Step: String, Codable, Sendable {
        case commit, nonce, reveal, confirm
    }

    public var step: Step
    public var value: String?
    public var accepted: Bool?

    public init(step: Step, value: String? = nil, accepted: Bool? = nil) {
        self.step = step
        self.value = value
        self.accepted = accepted
    }
}

public struct SessionStateMessage: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable {
        /// The host does not know this display yet; pairing messages follow.
        case pairing
        /// The host is waiting for the user to allow this device (USB / local connections).
        case awaitingApproval
        /// Authenticated; the display may send displayInfo.
        case ready
        /// The host user declined, or pairing failed.
        case denied
    }

    public var state: State
    public var message: String?

    public init(state: State, message: String? = nil) {
        self.state = state
        self.message = message
    }
}

public struct DisplayInfoMessage: Codable, Sendable, Equatable {
    /// Physical pixels of the receiving panel in its current orientation.
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var widthMillimeters: Double
    public var heightMillimeters: Double
    public var refreshRate: Double
    /// Decodable codecs in order of preference: "hevc", "h264".
    public var codecs: [String]
    public var maxDecodeWidth: Int?
    public var maxDecodeHeight: Int?
    /// "landscape" or "portrait".
    public var orientation: String?
    /// Audio formats the display can play ("pcm_s16le"); absent on displays that cannot play sound.
    /// The host sends audio messages only to displays that list a format here.
    public var audio: [String]?

    public init(pixelWidth: Int, pixelHeight: Int, widthMillimeters: Double, heightMillimeters: Double, refreshRate: Double, codecs: [String], maxDecodeWidth: Int? = nil, maxDecodeHeight: Int? = nil, orientation: String? = nil, audio: [String]? = nil) {
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.widthMillimeters = widthMillimeters
        self.heightMillimeters = heightMillimeters
        self.refreshRate = refreshRate
        self.codecs = codecs
        self.maxDecodeWidth = maxDecodeWidth
        self.maxDecodeHeight = maxDecodeHeight
        self.orientation = orientation
        self.audio = audio
    }

    public var isPortrait: Bool { pixelHeight > pixelWidth }
    public var canPlayAudio: Bool { audio?.contains(AudioWireFormat.codec) == true }
}

public enum VideoCodec: String, Codable, Sendable {
    case hevc
    case h264
}

public struct StreamStartMessage: Codable, Sendable, Equatable {
    public var streamId: UInt32
    public var codec: VideoCodec
    public var width: Int
    public var height: Int
    public var fps: Int
    /// "displayP3" or "sRGB": the RGB space the decoded pixels are encoded in (both use the sRGB transfer curve).
    public var colorSpace: String
    /// YCbCr matrix, always "bt709" in protocol version 1.
    public var matrix: String
    public var fullRange: Bool

    public init(streamId: UInt32, codec: VideoCodec, width: Int, height: Int, fps: Int, colorSpace: String, matrix: String = "bt709", fullRange: Bool) {
        self.streamId = streamId
        self.codec = codec
        self.width = width
        self.height = height
        self.fps = fps
        self.colorSpace = colorSpace
        self.matrix = matrix
        self.fullRange = fullRange
    }
}

public struct StreamStopMessage: Codable, Sendable, Equatable {
    public var streamId: UInt32
    public var reason: String

    public init(streamId: UInt32, reason: String) {
        self.streamId = streamId
        self.reason = reason
    }
}

public struct KeyframeRequestMessage: Codable, Sendable, Equatable {
    public var streamId: UInt32
    public var reason: String

    public init(streamId: UInt32, reason: String) {
        self.streamId = streamId
        self.reason = reason
    }
}

public struct StatsMessage: Codable, Sendable, Equatable {
    public var fps: Double
    public var latencyMs: Double?
    public var decodeMs: Double?
    public var droppedFrames: Int
    public var batteryPercent: Int?
    public var charging: Bool?
    public var chargingWatts: Double?

    public init(fps: Double, latencyMs: Double? = nil, decodeMs: Double? = nil, droppedFrames: Int = 0, batteryPercent: Int? = nil, charging: Bool? = nil, chargingWatts: Double? = nil) {
        self.fps = fps
        self.latencyMs = latencyMs
        self.decodeMs = decodeMs
        self.droppedFrames = droppedFrames
        self.batteryPercent = batteryPercent
        self.charging = charging
        self.chargingWatts = chargingWatts
    }
}

public struct ActivateMessage: Codable, Sendable, Equatable {
    public var active: Bool

    public init(active: Bool) {
        self.active = active
    }
}

/// The audio format of protocol version 1: 48 kHz stereo, interleaved signed 16-bit little-endian samples.
public enum AudioWireFormat {
    public static let codec = "pcm_s16le"
    public static let sampleRate = 48_000
    public static let channels = 2
    public static let bytesPerFrame = channels * MemoryLayout<Int16>.size
}

public struct AudioStartMessage: Codable, Sendable, Equatable {
    /// Changes whenever the host restarts capture; the display then discards what it buffered.
    public var streamId: UInt32
    public var codec: String
    public var sampleRate: Int
    public var channels: Int

    public init(streamId: UInt32, codec: String = AudioWireFormat.codec, sampleRate: Int = AudioWireFormat.sampleRate, channels: Int = AudioWireFormat.channels) {
        self.streamId = streamId
        self.codec = codec
        self.sampleRate = sampleRate
        self.channels = channels
    }
}

public struct AudioStopMessage: Codable, Sendable, Equatable {
    public var streamId: UInt32

    public init(streamId: UInt32) {
        self.streamId = streamId
    }
}

public struct ByeMessage: Codable, Sendable, Equatable {
    public var reason: String

    public init(reason: String) {
        self.reason = reason
    }
}

// MARK: - Binary messages

public struct FrameAckMessage: Sendable, Equatable {
    public var streamId: UInt32
    public var frameId: UInt64

    public init(streamId: UInt32, frameId: UInt64) {
        self.streamId = streamId
        self.frameId = frameId
    }

    public func serialized() -> Data {
        var writer = ByteWriter(capacity: 12)
        writer.write(streamId)
        writer.write(frameId)
        return writer.data
    }

    public static func parse(_ data: Data) throws -> FrameAckMessage {
        var reader = ByteReader(data)
        return FrameAckMessage(streamId: try reader.readUInt32(), frameId: try reader.readUInt64())
    }
}

public struct PingMessage: Sendable, Equatable {
    public var sentAt: UInt64

    public init(sentAt: UInt64) {
        self.sentAt = sentAt
    }

    public func serialized() -> Data {
        var writer = ByteWriter(capacity: 8)
        writer.write(sentAt)
        return writer.data
    }

    public static func parse(_ data: Data) throws -> PingMessage {
        var reader = ByteReader(data)
        return PingMessage(sentAt: try reader.readUInt64())
    }
}

public struct PongMessage: Sendable, Equatable {
    /// Echo of the ping's timestamp (sender's clock).
    public var pingSentAt: UInt64
    /// Responder's clock when the ping was answered.
    public var respondedAt: UInt64

    public init(pingSentAt: UInt64, respondedAt: UInt64) {
        self.pingSentAt = pingSentAt
        self.respondedAt = respondedAt
    }

    public func serialized() -> Data {
        var writer = ByteWriter(capacity: 16)
        writer.write(pingSentAt)
        writer.write(respondedAt)
        return writer.data
    }

    public static func parse(_ data: Data) throws -> PongMessage {
        var reader = ByteReader(data)
        return PongMessage(pingSentAt: try reader.readUInt64(), respondedAt: try reader.readUInt64())
    }
}

/// `u32 streamId, u64 captureTimeNanos (host clock), then interleaved PCM samples`.
public struct AudioFramePacket: Sendable, Equatable {
    public var streamId: UInt32
    public var captureTimeNanos: UInt64
    public var pcm: Data

    public init(streamId: UInt32, captureTimeNanos: UInt64, pcm: Data) {
        self.streamId = streamId
        self.captureTimeNanos = captureTimeNanos
        self.pcm = pcm
    }

    public var frameCount: Int { pcm.count / AudioWireFormat.bytesPerFrame }

    public func serialized() -> Data {
        var writer = ByteWriter(capacity: 12 + pcm.count)
        writer.write(streamId)
        writer.write(captureTimeNanos)
        writer.write(pcm)
        return writer.data
    }

    public static func parse(_ data: Data) throws -> AudioFramePacket {
        var reader = ByteReader(data)
        let streamId = try reader.readUInt32()
        let captureTime = try reader.readUInt64()
        let pcm = reader.readRemaining()
        guard pcm.count % AudioWireFormat.bytesPerFrame == 0 else { throw WireError.malformed("audio frame of \(pcm.count) bytes") }
        return AudioFramePacket(streamId: streamId, captureTimeNanos: captureTime, pcm: pcm)
    }
}

public enum JSONCoding {
    public static func encode<T: Encodable>(_ value: T) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Encoding our own simple value types cannot fail.
        return (try? encoder.encode(value)) ?? Data("{}".utf8)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw WireError.malformed("\(T.self): \(error)")
        }
    }
}
