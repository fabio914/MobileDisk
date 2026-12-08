import Foundation

/// XDR (RFC 4506) decoding and encoding: big-endian 32-bit words, with variable-length data
/// padded to a multiple of four bytes.
enum XDRError: Error {
    case truncated
    case tooLong
}

struct XDRReader {
    private let bytes: [UInt8]
    private(set) var offset: Int

    init(_ bytes: [UInt8], offset: Int = 0) {
        self.bytes = bytes
        self.offset = offset
    }

    var remaining: Int { bytes.count - offset }

    mutating func u32() throws -> UInt32 {
        guard remaining >= 4 else { throw XDRError.truncated }
        let value = UInt32(bytes[offset]) << 24 | UInt32(bytes[offset + 1]) << 16
            | UInt32(bytes[offset + 2]) << 8 | UInt32(bytes[offset + 3])
        offset += 4
        return value
    }

    mutating func u64() throws -> UInt64 {
        let high = try u32()
        let low = try u32()
        return UInt64(high) << 32 | UInt64(low)
    }

    mutating func bool() throws -> Bool { try u32() != 0 }

    /// Fixed-length opaque data, as a slice of the message (no copy).
    mutating func fixedOpaqueSlice(_ count: Int) throws -> ArraySlice<UInt8> {
        let padded = (count + 3) & ~3
        guard count >= 0, remaining >= padded else { throw XDRError.truncated }
        let slice = bytes[offset..<(offset + count)]
        offset += padded
        return slice
    }

    mutating func fixedOpaque(_ count: Int) throws -> [UInt8] { Array(try fixedOpaqueSlice(count)) }

    /// Variable-length opaque data, as a slice of the message (no copy).
    mutating func opaqueSlice(max: Int = Int.max) throws -> ArraySlice<UInt8> {
        let count = Int(try u32())
        guard count <= max else { throw XDRError.tooLong }
        return try fixedOpaqueSlice(count)
    }

    mutating func opaque(max: Int = Int.max) throws -> [UInt8] { Array(try opaqueSlice(max: max)) }

    mutating func string(max: Int = 4096) throws -> String {
        String(decoding: try opaqueSlice(max: max), as: UTF8.self)
    }
}

struct XDRWriter {
    private(set) var bytes: [UInt8] = []

    init(capacity: Int = 512) {
        bytes.reserveCapacity(capacity)
    }

    var count: Int { bytes.count }

    mutating func u32(_ value: UInt32) {
        bytes.append(UInt8(truncatingIfNeeded: value >> 24))
        bytes.append(UInt8(truncatingIfNeeded: value >> 16))
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        bytes.append(UInt8(truncatingIfNeeded: value))
    }

    mutating func u64(_ value: UInt64) {
        u32(UInt32(truncatingIfNeeded: value >> 32))
        u32(UInt32(truncatingIfNeeded: value))
    }

    mutating func bool(_ value: Bool) { u32(value ? 1 : 0) }

    mutating func fixedOpaque<C: Collection>(_ data: C) where C.Element == UInt8 {
        bytes.append(contentsOf: data)
        pad(data.count)
    }

    mutating func opaque<C: Collection>(_ data: C) where C.Element == UInt8 {
        u32(UInt32(data.count))
        fixedOpaque(data)
    }

    mutating func string(_ value: String) { opaque(Array(value.utf8)) }

    /// Appends variable-length opaque data produced by `fill`, which writes at most `maxCount`
    /// bytes into the buffer it gets and returns how many it wrote (or a negative value on error,
    /// in which case nothing is appended and the error value is returned).
    mutating func opaque(maxCount: Int, fill: (UnsafeMutableRawBufferPointer) -> Int) -> Int {
        // Fill a raw buffer, then append it with one copy. (Growing the array with zeros first
        // goes element by element in unoptimized builds, which made reads 10 times slower.)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: max(maxCount, 1), alignment: 16)
        defer { buffer.deallocate() }
        let written = fill(UnsafeMutableRawBufferPointer(rebasing: buffer[0..<maxCount]))
        guard written >= 0 else { return written }
        u32(UInt32(written))
        bytes.append(contentsOf: UnsafeRawBufferPointer(rebasing: buffer[0..<written]))
        pad(written)
        return written
    }

    mutating func setU32(_ value: UInt32, at offset: Int) {
        bytes[offset] = UInt8(truncatingIfNeeded: value >> 24)
        bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 16)
        bytes[offset + 2] = UInt8(truncatingIfNeeded: value >> 8)
        bytes[offset + 3] = UInt8(truncatingIfNeeded: value)
    }

    private mutating func pad(_ count: Int) {
        for _ in 0..<((4 - count % 4) % 4) { bytes.append(0) }
    }
}
