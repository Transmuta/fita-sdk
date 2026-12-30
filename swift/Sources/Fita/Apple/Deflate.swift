#if canImport(Compression)
import Compression
import Foundation

extension Gzip {
    /// Raw deflate, by the system: its `COMPRESSION_ZLIB` has no header of zlib's.
    static func deflate(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        var out = Data(count: data.count)
        let size = out.withUnsafeMutableBytes { to in
            data.withUnsafeBytes { from -> Int in
                guard let to = to.bindMemory(to: UInt8.self).baseAddress, let from = from.bindMemory(to: UInt8.self).baseAddress else {
                    return 0
                }
                return compression_encode_buffer(to, data.count, from, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        // zero: it did not fit, and so would not get smaller
        return size > 0 ? out.prefix(size) : nil
    }
}
#endif
