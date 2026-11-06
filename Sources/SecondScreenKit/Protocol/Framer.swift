import Foundation

public enum Framer {
    public static func encode(_ type: MessageType, _ payload: Data) -> Data {
        var data = Data(capacity: WireProtocol.headerSize + payload.count)
        data.append(type.rawValue)
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }
}

/// Incrementally reassembles messages from an arbitrary chunked byte stream.
public struct FrameDecoder {
    private var buffer = Data()
    private var readOffset = 0

    public init() {}

    public var bufferedByteCount: Int { buffer.count - readOffset }

    public mutating func append(_ data: Data) {
        if readOffset > 0, readOffset >= buffer.count / 2 {
            // Compact: copy the unread tail into a fresh buffer (indices restart at 0).
            buffer = buffer.subdata(in: (buffer.startIndex + readOffset)..<buffer.endIndex)
            readOffset = 0
        }
        buffer.append(data)
    }

    /// Returns the next complete message, nil when more bytes are needed.
    /// Unknown message types are skipped so that newer peers can add messages without breaking older ones.
    public mutating func next() throws -> WireMessage? {
        while true {
            let available = buffer.count - readOffset
            guard available >= WireProtocol.headerSize else { return nil }
            let base = buffer.startIndex + readOffset
            let rawType = buffer[base]
            let length = Int(buffer[base + 1]) << 24 | Int(buffer[base + 2]) << 16 | Int(buffer[base + 3]) << 8 | Int(buffer[base + 4])
            guard length <= WireProtocol.maxPayloadSize else { throw WireError.payloadTooLarge(length) }
            guard available >= WireProtocol.headerSize + length else { return nil }
            let payloadStart = base + WireProtocol.headerSize
            let payload = buffer.subdata(in: payloadStart..<(payloadStart + length))
            readOffset += WireProtocol.headerSize + length
            if let type = MessageType(rawValue: rawType) {
                return WireMessage(type: type, payload: payload)
            }
        }
    }
}
