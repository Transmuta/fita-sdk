import Foundation

/// A body in gzip (RFC 1952). What compresses is the system's (`Compression`); its raw deflate goes here between the
/// header and the sum that gzip asks for.
enum Gzip {
    private static let table: [UInt32] = (0..<256).map { byte in
        (0..<8).reduce(UInt32(byte)) { value, _ in value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
    }

    /// `nil` where the system cannot compress, or when it would not get smaller.
    static func pack(_ data: Data) -> Data? {
        #if canImport(Compression)
        return deflate(data).map { frame($0, of: data) }
        #else
        return nil
        #endif
    }

    /// `deflated` with what is around it. `data`: what it was.
    static func frame(_ deflated: Data, of data: Data) -> Data {
        var out = Data(capacity: deflated.count + 18)
        // deflate, with no name and no time, from an unknown system
        out.append(contentsOf: [0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 0xFF])
        out.append(deflated)
        for number in [sum(data), UInt32(truncatingIfNeeded: data.count)] {
            withUnsafeBytes(of: number.littleEndian) { out.append(contentsOf: $0) }
        }
        return out
    }

    /// CRC-32.
    static func sum(_ data: Data) -> UInt32 {
        table.withUnsafeBufferPointer { table in
            data.withUnsafeBytes { bytes in
                ~bytes.reduce(~UInt32(0)) { table[Int(UInt8(truncatingIfNeeded: $0) ^ $1)] ^ ($0 >> 8) }
            }
        }
    }
}
