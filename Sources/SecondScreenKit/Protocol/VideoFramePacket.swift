import Foundation

/// One encoded video frame on the wire.
///
/// Layout (big endian):
/// ```
/// u32 streamId
/// u64 frameId
/// u64 captureTimeNanos   (host monotonic clock)
/// u8  flags              (bit 0: keyframe)
/// u8  parameterSetCount  (VPS/SPS/PPS for HEVC, SPS/PPS for H.264; only on keyframes)
/// repeated: u16 length, bytes (raw NAL unit without start code)
/// rest: NAL units, each prefixed with a 4-byte big-endian length
/// ```
public struct VideoFramePacket: Sendable, Equatable {
    public var streamId: UInt32
    public var frameId: UInt64
    public var captureTimeNanos: UInt64
    public var isKeyframe: Bool
    public var parameterSets: [Data]
    public var nalUnits: Data

    public init(streamId: UInt32, frameId: UInt64, captureTimeNanos: UInt64, isKeyframe: Bool, parameterSets: [Data], nalUnits: Data) {
        self.streamId = streamId
        self.frameId = frameId
        self.captureTimeNanos = captureTimeNanos
        self.isKeyframe = isKeyframe
        self.parameterSets = parameterSets
        self.nalUnits = nalUnits
    }

    public func serialized() -> Data {
        var writer = ByteWriter(capacity: 32 + parameterSets.reduce(0) { $0 + $1.count + 2 } + nalUnits.count)
        writer.write(streamId)
        writer.write(frameId)
        writer.write(captureTimeNanos)
        writer.write(UInt8(isKeyframe ? 1 : 0))
        writer.write(UInt8(parameterSets.count))
        for set in parameterSets {
            writer.write(UInt16(set.count))
            writer.write(set)
        }
        writer.write(nalUnits)
        return writer.data
    }

    public static func parse(_ data: Data) throws -> VideoFramePacket {
        var reader = ByteReader(data)
        let streamId = try reader.readUInt32()
        let frameId = try reader.readUInt64()
        let capture = try reader.readUInt64()
        let flags = try reader.readUInt8()
        let count = Int(try reader.readUInt8())
        var sets: [Data] = []
        sets.reserveCapacity(count)
        for _ in 0..<count {
            let length = Int(try reader.readUInt16())
            sets.append(try reader.readData(count: length))
        }
        return VideoFramePacket(
            streamId: streamId,
            frameId: frameId,
            captureTimeNanos: capture,
            isKeyframe: flags & 1 != 0,
            parameterSets: sets,
            nalUnits: reader.readRemaining()
        )
    }
}

public enum NALUnits {
    /// Splits 4-byte length-prefixed NAL data into individual units (without prefixes).
    public static func split(lengthPrefixed data: Data) throws -> [Data] {
        var units: [Data] = []
        var reader = ByteReader(data)
        while reader.remaining > 0 {
            let length = Int(try reader.readUInt32())
            guard length > 0 else { throw WireError.malformed("NAL unit length 0") }
            units.append(try reader.readData(count: length))
        }
        return units
    }

    /// Converts 4-byte length prefixes to Annex B start codes (same size, so it is done in place on a copy).
    public static func annexB(fromLengthPrefixed data: Data) throws -> Data {
        var output = data
        var offset = 0
        try output.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            while offset < bytes.count {
                guard offset + 4 <= bytes.count else { throw WireError.truncated("NAL length") }
                let length = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
                guard length > 0, offset + 4 + length <= bytes.count else { throw WireError.malformed("NAL length") }
                bytes[offset] = 0; bytes[offset + 1] = 0; bytes[offset + 2] = 0; bytes[offset + 3] = 1
                offset += 4 + length
            }
        }
        return output
    }
}
