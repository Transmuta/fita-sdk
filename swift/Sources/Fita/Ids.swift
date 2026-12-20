import Foundation

/// The ids the SDK draws at random: the device's, the visit's and the ones in the `traceparent`.
enum Ids {
    /// The mark in the id of a span created on a device (`contract/browser.json`): it is how Fita knows that
    /// the server's entry span is a root. Without it, the request disappears from the request list.
    static let deviceMark = "f17af17a"

    /// An id of 22 letters and digits.
    static func random() -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<22).map { _ in alphabet[Int.random(in: 0..<alphabet.count)] })
    }

    static func isRandom(_ text: String) -> Bool {
        text.utf8.count >= 8 && text.utf8.count <= 64
            && text.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
    }

    /// `bytes` random bytes, in hexadecimal.
    static func hex(_ bytes: Int) -> String {
        (0..<bytes).map { _ in
            let pair = String(UInt8.random(in: 0...255), radix: 16)
            return pair.count == 1 ? "0" + pair : pair
        }.joined()
    }

    /// A new `traceparent`, with the device's mark.
    static func traceparent() -> String {
        "00-\(hex(16))-\(deviceMark)\(hex(4))-01"
    }
}
