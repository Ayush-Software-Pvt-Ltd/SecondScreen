import Foundation

/// Big-endian binary writer.
public struct ByteWriter {
    public private(set) var data: Data

    public init(capacity: Int = 64) {
        data = Data()
        data.reserveCapacity(capacity)
    }

    public mutating func write(_ value: UInt8) {
        data.append(value)
    }

    public mutating func write(_ value: UInt16) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    public mutating func write(_ value: UInt32) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    public mutating func write(_ value: UInt64) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    public mutating func write(_ bytes: Data) {
        data.append(bytes)
    }
}

/// Big-endian binary reader over a Data value (which may be a slice with a non-zero start index).
public struct ByteReader {
    private let data: Data
    public private(set) var offset: Int

    public init(_ data: Data) {
        self.data = data
        self.offset = data.startIndex
    }

    public var remaining: Int { data.endIndex - offset }

    public mutating func readUInt8() throws -> UInt8 {
        guard remaining >= 1 else { throw WireError.truncated("UInt8") }
        defer { offset += 1 }
        return data[offset]
    }

    public mutating func readUInt16() throws -> UInt16 {
        guard remaining >= 2 else { throw WireError.truncated("UInt16") }
        var value: UInt16 = 0
        for index in 0..<2 { value = value << 8 | UInt16(data[offset + index]) }
        offset += 2
        return value
    }

    public mutating func readUInt32() throws -> UInt32 {
        guard remaining >= 4 else { throw WireError.truncated("UInt32") }
        var value: UInt32 = 0
        for index in 0..<4 { value = value << 8 | UInt32(data[offset + index]) }
        offset += 4
        return value
    }

    public mutating func readUInt64() throws -> UInt64 {
        guard remaining >= 8 else { throw WireError.truncated("UInt64") }
        var value: UInt64 = 0
        for index in 0..<8 { value = value << 8 | UInt64(data[offset + index]) }
        offset += 8
        return value
    }

    public mutating func readData(count: Int) throws -> Data {
        guard count >= 0, remaining >= count else { throw WireError.truncated("bytes") }
        defer { offset += count }
        return data.subdata(in: offset..<(offset + count))
    }

    public mutating func readRemaining() -> Data {
        defer { offset = data.endIndex }
        return data.subdata(in: offset..<data.endIndex)
    }
}
