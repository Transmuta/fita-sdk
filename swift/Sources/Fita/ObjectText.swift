import Foundation

/// The object the app turned into text before sending: the `description` of a dictionary (`["password": "s3"]`),
/// of a struct or of an enum (`User(id: 7, password: "s3")`), a JSON in the message, the dump another language
/// wrote.
///
/// The field name is right there, in the middle of the text, and the value is hidden by the same rule as fields
/// (`Redact.isSecretName`). The rule is the one in `contract/redact.json`, in `objects_about`, with three more
/// ways, which are Swift's own:
///   - a value that is a type with arguments (`Optional("a, b")`, `Password(value: "a, b")`) is hidden whole, up
///     to the closing parenthesis: by the common rule, it would only go up to the comma;
///   - a value that starts with `Optional(` belongs to a field, like one that starts with a quote: it is what
///     interpolating an optional writes (`password: Optional("s3")`);
///   - the key `AnyHashable("password")`, from a dictionary like a notification's `userInfo`, is the name.
///
/// It is a single pass, forward, over the UTF-8 bytes and without a regular expression: the cost is linear on a
/// text that comes from outside. Everything the rule looks for is ASCII, so no cut falls in the middle of a
/// character.
struct ObjectText {
    private let bytes: [UInt8]
    private let policy: Redact

    /// The text with the value of each field with a secret name hidden.
    /// `cover` says what goes in the place of the whole value, quotes included.
    static func hide(_ text: String, _ policy: Redact, _ cover: ((ArraySlice<UInt8>) -> [UInt8])? = nil) -> String {
        ObjectText(bytes: Array(text.utf8), policy: policy).hidden(cover) ?? text
    }

    /// Where the value of a field that starts there ends, whatever it is: quoted, a list, an object or bare.
    static func endOfValue(_ bytes: [UInt8], _ start: Int) -> Int {
        guard start < bytes.count else { return start }
        let text = ObjectText(bytes: bytes, policy: Redact())
        return text.end(of: Value(start: start, stop: stopAtParen), quote: text.quote(at: start)) ?? bytes.count
    }

    /// After the quote that closes the one at `quote`, which has backslashes before it from `start` on, or `nil`.
    static func closingQuote(_ bytes: [UInt8], _ start: Int, _ quote: Int) -> Int? {
        ObjectText(bytes: bytes, policy: Redact()).closingQuote(from: start, quote)
    }

    /// After the pair that closes the list or the object that opens there, or the end of the text.
    static func endOfGroup(_ bytes: [UInt8], _ start: Int) -> Int {
        ObjectText(bytes: bytes, policy: Redact()).closing(
            from: start, open: [Ascii.openBrace, Ascii.openBracket], close: [Ascii.closeBrace, Ascii.closeBracket])
    }

    /// `nil` when there is nothing to hide.
    private func hidden(_ cover: ((ArraySlice<UInt8>) -> [UInt8])?) -> String? {
        var out: [UInt8] = []
        var from = 0
        var i = 0
        while i < bytes.count {
            guard Ascii.isName(bytes[i]) else {
                i += 1
                continue
            }
            let start = i
            while i < bytes.count, Ascii.isName(bytes[i]) { i += 1 }
            if policy.isTooShort(i - start) { continue }
            // `[redacted]`, of which a text may have thousands: between brackets, a name comes before ` =>`
            if has(Ascii.closeBracket, at: i), !has(Ascii.space, at: i + 1), !has(Ascii.equals, at: i + 1) { continue }
            // the name last: it is what costs the most, and almost no word in a text is a field
            guard let value = value(of: start..<i) else { continue }
            let name = String(decoding: bytes[start..<i], as: UTF8.self)
            guard policy.isSecretName(name) else { continue }
            let quote = quote(at: value.start)
            let end = end(of: value, quote: quote)
            if end == value.start { continue }
            // `true` or a count of tokens, written with no quotes, cannot be a secret
            if quote == nil, let end, !Ascii.opensGroup(bytes[value.start]),
                !policy.isSecretName(name, ObjectText.bareValue(String(decoding: bytes[value.start..<end], as: UTF8.self)))
            {
                continue
            }
            out += bytes[from..<value.start]
            i = end ?? bytes.count
            from = i
            if let cover {
                out += cover(bytes[value.start..<i])
                continue
            }
            let mark = quote.map { bytes[value.start...$0] } ?? []
            out += mark + Array(Redact.redacted.utf8)
            // without the closing quote, the text was cut in the middle of the value
            if end != nil { out += mark }
        }
        return from == 0 ? nil : String(decoding: out + bytes[from...], as: UTF8.self)
    }

    /// What a value written with no quotes is: `true` and `false`, a number, or the text itself. What comes after it in
    /// a sentence or closes the object (`500,`, `500}`) is not part of it.
    static func bareValue(_ text: String) -> JSON {
        var value = Substring(text)
        while let last = value.last, ",;)}]".contains(last) { value.removeLast() }
        switch value.lowercased() {
        case "true": return .bool(true)
        case "false": return .bool(false)
        default: break
        }
        let parts = (value.first == "-" ? value.dropFirst() : value).split(separator: ".", omittingEmptySubsequences: false)
        let isNumber = parts.count <= 2 && parts.allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy(Ascii.isDigit) }
        return isNumber ? .double(Double(value) ?? 0) : .string(text)
    }

    // MARK: - The field

    /// The value of a field: where it starts, and what ends it when it is not quoted.
    private struct Value {
        let start: Int
        let stop: [UInt8]
        /// Whether only `Optional(` says it is one: it ends at its parenthesis when another field may come after it.
        var isOptional = false
    }

    private static let stopAtLine = Array("\r\n".utf8)
    private static let stopAtSpace = Array(",}] \r\n".utf8)
    private static let stopAtParen = Array(",}])\r\n".utf8)
    private static let fieldSigns = Array("\"'`:=([{".utf8)
    private static let optional = Array("Optional(".utf8)
    private static let anyHashable = Array("AnyHashable(".utf8)

    /// The value of the field with this name, or `nil` when the word is not a field's name: it is what separates the
    /// object from prose ("the token: expired yesterday").
    private func value(of name: Range<Int>) -> Value? {
        let before = name.lowerBound > 0 ? bytes[name.lowerBound - 1] : 0
        let closing = quote(at: name.upperBound).flatMap { bytes[$0] == before ? $0 : nil }
        var isHashable = false
        let bracket = before == Ascii.openBracket && has(Ascii.closeBracket, at: name.upperBound)  // PHP's [name] =>
        var at = name.upperBound
        if let closing {
            at = closing + 1
            // the same quote, with the same backslashes, opens the name
            let opening = name.lowerBound - (at - name.upperBound)
            if has(Ascii.closeParen, at: at), has(ObjectText.anyHashable, at: opening - ObjectText.anyHashable.count) {
                at += 1
                isHashable = true
            }
        } else if bracket {
            at += 1
        }
        at = skipSpaces(from: at)
        let colon = has(Ascii.colon, at: at)
        if has(Ascii.equals, at: at), has(Ascii.greater, at: at + 1) {
            at += 2
        } else if colon || has(Ascii.equals, at: at), !bracket {
            at += 1
        } else {
            return nil
        }
        // `Token::new` is a name in code, and `token == x`, a comparison
        if has(Ascii.colon, at: at) || has(Ascii.equals, at: at) { return nil }
        var start = skipSpaces(from: at)
        // after a name only this SDK looks for, any other space too: with it in the value, the value would go up to the
        // name of the next field
        while isHashable, start < bytes.count, bytes[start] <= Ascii.space || bytes[start] >= 0x80 { start += 1 }
        guard start < bytes.count else { return nil }
        if bracket { return Value(start: start, stop: ObjectText.stopAtLine) }
        // `name:value` with no space is how Go writes a map; `name://`, an address
        let glued = colon && !has(Ascii.space, at: at) && !(has(Ascii.slash, at: start) && has(Ascii.slash, at: start + 1))
        let isField =
            closing != nil || glued || Ascii.opensField(before)
            || Ascii.opensField(beforeSpace(name.lowerBound))
            || quote(at: start) != nil
        guard isField || has(ObjectText.optional, at: start) else { return nil }
        return Value(start: start, stop: closing != nil || glued ? ObjectText.stopAtSpace : ObjectText.stopAtParen, isOptional: !isField)
    }

    /// Where the value ends; `quote` is the quote that opens it. Open and without the closing quote, `nil`.
    private func end(of value: Value, quote: Int?) -> Int? {
        if let quote { return closingQuote(from: value.start, quote) }
        if Ascii.opensGroup(bytes[value.start]) {
            return closing(from: value.start, open: [Ascii.openBrace, Ascii.openBracket], close: [Ascii.closeBrace, Ascii.closeBracket])
        }
        var end = value.start
        // more than one: a private type is written as `Shop.(unknown context at $1f).Password(…)`
        while let paren = arguments(at: end) {
            end = closing(from: paren, open: [Ascii.openParen], close: [Ascii.closeParen])
        }
        let closed = end
        while end < bytes.count, !value.stop.contains(bytes[end]) {
            // to the comma, the value of the next field would go out from there on
            if value.isOptional, ObjectText.fieldSigns.contains(bytes[end]) { return closed }
            end += 1
        }
        while end > value.start, bytes[end - 1] == Ascii.space { end -= 1 }
        return end
    }

    /// The parenthesis of `Optional(…)` or of `Shop.Password(…)`, if that is what starts at `start`.
    private func arguments(at start: Int) -> Int? {
        var at = start
        while at < bytes.count, Ascii.isName(bytes[at]) || bytes[at] == Ascii.dot { at += 1 }
        return at > start && has(Ascii.openParen, at: at) ? at : nil
    }

    // MARK: - Moving through the text

    private func has(_ byte: UInt8, at i: Int) -> Bool {
        i < bytes.count && bytes[i] == byte
    }

    private func has(_ text: [UInt8], at i: Int) -> Bool {
        i >= 0 && i + text.count <= bytes.count && bytes[i..<i + text.count].elementsEqual(text)
    }

    private func skip(_ byte: UInt8, from start: Int) -> Int {
        var at = start
        while at < bytes.count, bytes[at] == byte { at += 1 }
        return at
    }

    private func skipSpaces(from start: Int) -> Int {
        var at = start
        while case let size = Ascii.spaceSize(bytes, at), size > 0 { at += size }
        return at
    }

    /// What comes before the one space that is before that place.
    private func beforeSpace(_ at: Int) -> UInt8 {
        guard let size = (1...3).first(where: { at > $0 && Ascii.spaceSize(bytes, at - $0) == $0 }) else { return 0 }
        return bytes[at - size - 1]
    }

    /// The quote that starts at `i`, after the backslashes of a JSON inside another.
    private func quote(at i: Int) -> Int? {
        let at = skip(Ascii.backslash, from: i)
        return at < bytes.count && Ascii.isQuote(bytes[at]) ? at : nil
    }

    /// After the quote that closes the one at `quote` (with the backslashes, from `start`): the same one, with the
    /// same number of backslashes before it.
    private func closingQuote(from start: Int, _ quote: Int) -> Int? {
        var slashes = 0
        for i in (quote + 1)..<max(quote + 1, bytes.count) {
            if bytes[i] == bytes[quote], slashes == quote - start { return i + 1 }
            slashes = bytes[i] == Ascii.backslash ? slashes + 1 : 0
        }
        return nil
    }

    /// After the pair that closes what opens at `start`, not counting what is inside quotes; without it, the end of
    /// the text.
    private func closing(from start: Int, open: [UInt8], close: [UInt8]) -> Int {
        var depth = 0
        var i = start
        while i < bytes.count {
            let byte = bytes[i]
            if Ascii.isQuote(byte) || byte == Ascii.backslash {
                if let quote = quote(at: i) {
                    guard let end = closingQuote(from: i, quote) else { return bytes.count }
                    i = end
                } else {
                    // backslashes without a quote: skips them all at once, or each one would read again the ones left
                    i = skip(Ascii.backslash, from: i)
                }
                continue
            }
            if open.contains(byte) { depth += 1 }
            if close.contains(byte) {
                depth -= 1
                if depth == 0 { return i + 1 }
            }
            i += 1
        }
        return bytes.count
    }
}

/// The characters the rules look for, as UTF-8 bytes.
enum Ascii {
    static let space: UInt8 = 0x20
    static let newline: UInt8 = 0x0A
    static let quote: UInt8 = 0x22
    static let apostrophe: UInt8 = 0x27
    static let backtick: UInt8 = 0x60
    static let backslash: UInt8 = 0x5C
    static let openBrace: UInt8 = 0x7B
    static let closeBrace: UInt8 = 0x7D
    static let openBracket: UInt8 = 0x5B
    static let closeBracket: UInt8 = 0x5D
    static let openParen: UInt8 = 0x28
    static let closeParen: UInt8 = 0x29
    static let colon: UInt8 = 0x3A
    static let equals: UInt8 = 0x3D
    static let greater: UInt8 = 0x3E
    static let slash: UInt8 = 0x2F
    static let dot: UInt8 = 0x2E
    static let comma: UInt8 = 0x2C
    static let hyphen: UInt8 = 0x2D
    static let dollar: UInt8 = 0x24

    static func isQuote(_ byte: UInt8) -> Bool { byte == quote || byte == apostrophe }

    static func isSmall(_ byte: UInt8) -> Bool { (0x61...0x7A).contains(byte) }
    static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }
    static func isCapital(_ byte: UInt8) -> Bool { (0x41...0x5A).contains(byte) }

    /// The size of the space inside a line that is there (`spaces`, in `contract/redact.json`), or 0: each language has
    /// an idea of its own.
    static func spaceSize(_ bytes: [UInt8], _ at: Int) -> Int {
        guard at < bytes.count else { return 0 }
        switch bytes[at] {
        case space, 0x09, 0x0B, 0x0C: return 1
        case 0x80...: return Bytes.plainSpace(bytes, at)
        default: return 0
        }
    }

    /// What opens a list or an object.
    static func opensGroup(_ byte: UInt8) -> Bool { byte == openBrace || byte == openBracket }

    /// An ASCII letter, a digit, a hyphen or an underscore.
    static func isName(_ byte: UInt8) -> Bool {
        names.has[Int(byte)]
    }

    /// A table: it is asked of each byte of each text.
    private static let names = ByteSet("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")

    /// What comes before a field's name.
    static func opensField(_ byte: UInt8) -> Bool {
        byte == openBrace || byte == openBracket || byte == openParen || byte == comma
    }
}
