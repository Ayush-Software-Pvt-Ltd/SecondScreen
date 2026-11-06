import Foundation

/// Constants shared by every SecondScreen implementation (macOS host, macOS display, Android display).
/// See docs/PROTOCOL.md for the full specification.
public enum WireProtocol {
    public static let version = 1
    public static let bonjourServiceType = "_secondscreen._tcp"
    /// Loopback TCP port for developer connections (Android emulator via 10.0.2.2, or `adb reverse`).
    public static let localTCPPort: UInt16 = 47800
    /// Every message is `type (1 byte) + length (4 bytes, big endian) + payload`.
    public static let headerSize = 5
    public static let maxPayloadSize = 32 * 1024 * 1024
    /// Sent raw (unframed) by the host before its HELLO on unencrypted Android connections. A tablet that
    /// (re)opens the accessory may start reading in the middle of a message; it discards bytes until this marker.
    public static let syncMarker = Data("SECONDSCREENSYNC".utf8)
    /// Noise prologue, binds handshakes to this protocol and version.
    public static let noisePrologue = Data("SecondScreen/1".utf8)
}

public enum MessageType: UInt8, Sendable, CaseIterable {
    case hello = 0x01
    case pair = 0x02
    case sessionState = 0x03
    case displayInfo = 0x10
    case streamStart = 0x11
    case streamStop = 0x12
    case videoFrame = 0x20
    case frameAck = 0x21
    case keyframeRequest = 0x22
    case ping = 0x30
    case pong = 0x31
    case stats = 0x32
    case activate = 0x40
    case bye = 0x41
    case audioStart = 0x50
    case audioFrame = 0x51
    case audioStop = 0x52
}

public struct WireMessage: Sendable {
    public let type: MessageType
    public let payload: Data

    public init(type: MessageType, payload: Data) {
        self.type = type
        self.payload = payload
    }
}

public enum WireError: Error, CustomStringConvertible {
    case payloadTooLarge(Int)
    case truncated(String)
    case malformed(String)
    case unsupportedVersion(Int)

    public var description: String {
        switch self {
        case .payloadTooLarge(let size): "Message payload too large (\(size) bytes)"
        case .truncated(let what): "Truncated \(what)"
        case .malformed(let what): "Malformed \(what)"
        case .unsupportedVersion(let version): "Unsupported protocol version \(version)"
        }
    }
}
