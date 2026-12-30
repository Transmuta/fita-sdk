import Foundation

/// The secrets of a text by the name before them, and how the text is read around them.
///
/// What reads a text as a statement hides the values in it, and takes a number out of the middle of a secret
/// (`token=8S-4932-joRp…`): what is left would no longer be known as one, and would go out. So where that reading changes
/// something, the text is read again with each secret filled with a letter no text has, and the secret goes whole.
struct Secrets {
    let policy: Redact

    /// U+FDD0, which stands for a character of a secret: a letter for whoever reads the text, and one that no text has.
    private static let fill: [UInt8] = [0xEF, 0xB7, 0x90]

    /// What `read` leaves of the text, with each secret in it seen whole, or `nil` when nothing changes. `rest` is what
    /// the redaction hides after that.
    func around(_ text: String, _ rest: (String) -> String, _ read: (String) -> String?) -> String? {
        let plain = DriverText.hidePasswords(text)
        let whole = plain ?? text
        guard let out = read(whole) else { return plain }
        guard let filled = filled(whole) else { return out }
        return Secrets.unfilled(rest(read(filled) ?? filled))
    }

    /// The text without the long words that have a secret's name before them: `api_key: 8S-4932-joRpTiLi…`.
    func hideWords(_ text: String) -> String {
        guard let out = hideSpaced(Array(text.utf8), Secrets.isLong, { _ in Array(Redact.redacted.utf8) }) else { return text }
        return String(decoding: out, as: UTF8.self)
    }

    /// The text with every secret that has a number in it filled, so that nothing sees the number, or `nil` when it has
    /// none.
    private func filled(_ text: String) -> String? {
        guard text.utf8.contains(where: { $0 == Ascii.colon || $0 == Ascii.equals }) else { return nil }
        let fields = ObjectText.hide(text, policy, Secrets.fill)
        let params = policy.hideParams(fields) { String(decoding: Secrets.fill(ArraySlice($0.utf8)), as: UTF8.self) }
        let bytes = Array(params.utf8)
        let out = hideSpaced(bytes, Secrets.isRead, Secrets.allFilled) ?? bytes
        return out.elementsEqual(text.utf8) ? nil : String(decoding: out, as: UTF8.self)
    }

    private static func unfilled(_ text: String) -> String {
        let bytes = Array(text.utf8)
        var out: [UInt8] = []
        var at = 0
        while at < bytes.count {
            guard isFill(bytes, at) else {
                out.append(bytes[at])
                at += 1
                continue
            }
            while isFill(bytes, at) { at += fill.count }
            out += Array(Redact.redacted.utf8)
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func isFill(_ bytes: [UInt8], _ at: Int) -> Bool {
        at + fill.count <= bytes.count && bytes[at] == fill[0] && bytes[at + 1] == fill[1] && bytes[at + 2] == fill[2]
    }

    // MARK: - The value of a field and of a parameter

    /// What a quote, a bracket, a comma or a space says of the text around it stays.
    private static let around = ByteSet("\n\r\"'`\\$()[]{}<>,;|*%?")
    private static let hidden = Array("redacted".utf8)

    /// What is between quotes or brackets is all of it the secret's. With none, a word may be the statement's.
    private static func fill(_ value: ArraySlice<UInt8>) -> [UInt8] {
        if isNumber(value) { return Array(value) }
        let first = value.first { $0 != Ascii.backslash } ?? 0
        let isWhole = Ascii.isQuote(first) || (value.first.map(Ascii.opensGroup) ?? false)
        let bytes = Array(value)
        var out: [UInt8] = []
        var at = 0
        while at < bytes.count {
            let end = wordEnd(bytes, at, around)
            let piece = bytes[at..<end]
            let isSecret = (isWhole && !piece.elementsEqual(hidden)) || piece.contains(where: Ascii.isDigit)
            out += isSecret ? allFilled(piece) : Array(piece)
            at = end
            let size = max(1, Ascii.spaceSize(bytes, at))
            out += bytes[at..<min(bytes.count, at + size)]
            at += size
        }
        return out
    }

    private static func allFilled(_ piece: ArraySlice<UInt8>) -> [UInt8] {
        // one for each character
        Array(repeatElement(fill, count: piece.count { $0 & 0xC0 != 0x80 }).joined())
    }

    // MARK: - `api_key: 8S-4932-…` and `token = 8S-4932-…`: with a space there, the value may be prose or a column

    private static let ends = ByteSet("\n\r\"'`\\$()[]{}<>,;|*%?:=@&#")
    /// From this size on, a word with letters and digits isn't prose.
    private static let minSecret = 16

    /// The text with the values `isOne` accepts, among those of a secret's name and one word, covered.
    private func hideSpaced(
        _ bytes: [UInt8], _ isOne: (ArraySlice<UInt8>, UInt8) -> Bool, _ cover: (ArraySlice<UInt8>) -> [UInt8]
    ) -> [UInt8]? {
        var out: [UInt8] = []
        var from = 0
        var at = 0
        while let sign = bytes[at...].firstIndex(where: { $0 == Ascii.colon || $0 == Ascii.equals }) {
            at = sign + 1
            var start = at
            while case let size = Ascii.spaceSize(bytes, start), size > 0 { start += size }
            let end = Secrets.wordEnd(bytes, start, Secrets.ends)
            guard end > start, isOne(bytes[start..<end], end < bytes.count ? bytes[end] : 0),
                let name = Secrets.name(bytes, before: sign, from), policy.isSecretName(name)
            else { continue }
            out += bytes[from..<start] + cover(bytes[start..<end])
            from = end
            at = end
        }
        return from == 0 ? nil : out + bytes[from...]
    }

    private static func name(_ bytes: [UInt8], before sign: Int, _ from: Int) -> String? {
        var end = sign
        while let size = (1...3).first(where: { end - $0 >= from && Ascii.spaceSize(bytes, end - $0) == $0 }) { end -= size }
        var start = end
        while start > from, Ascii.isName(bytes[start - 1]) { start -= 1 }
        return start < end ? String(decoding: bytes[start..<end], as: UTF8.self) : nil
    }

    /// Before a `(`, it is the name of a function.
    private static func isLong(_ value: ArraySlice<UInt8>, _ next: UInt8) -> Bool {
        value.count >= minSecret && next != Ascii.openParen && value.contains(where: Ascii.isDigit)
            && value.contains { Ascii.isSmall($0) || Ascii.isCapital($0) } && value.count { $0 & 0xC0 != 0x80 } >= minSecret
    }

    /// A number in it that isn't the end of a name (`t1.token`): in a statement, it is hidden.
    private static func isRead(_ value: ArraySlice<UInt8>, _: UInt8) -> Bool {
        guard !isNumber(value) else { return false }
        var before = Ascii.hyphen
        for byte in value {
            if Ascii.isDigit(byte), before == Ascii.hyphen || !(Ascii.isName(before) || before == Ascii.dot) { return true }
            before = byte
        }
        return false
    }

    /// `12` and `1.5`: a number of the statement, which goes as any other.
    private static func isNumber(_ value: ArraySlice<UInt8>) -> Bool {
        let parts = value.split(separator: Ascii.dot, omittingEmptySubsequences: false)
        return parts.count <= 2 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(Ascii.isDigit) }
    }

    /// Where what starts at `at` ends: at a space, or at one of `ends`.
    private static func wordEnd(_ bytes: [UInt8], _ at: Int, _ ends: ByteSet) -> Int {
        var end = at
        while end < bytes.count, !ends.has[Int(bytes[end])], Ascii.spaceSize(bytes, end) == 0 { end += 1 }
        return end
    }
}
