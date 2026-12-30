import Foundation

/// An object with a query that the app turned into text, a JSON or a `description` (`query_logs_about`, in
/// `contract/driver_text.json`): `{"query":"select … = ?","bindings":["ana"],"time":0.5}`. The query stays without its
/// values, and the parameters beside it go. With no statement in it, the text is the app's.
enum QueryFields {
    private struct Field {
        let isQuery: Bool
        let from: Int
        let to: Int
    }

    static func values(_ text: Bytes, mysql: Bool, _ sentences: Sentences?) -> [Range<Int>] {
        guard text.first(of: opens, from: 0) < text.count, mayHaveOne(text) else { return [] }
        // knex's has a rule of its own
        guard text.find(knex, from: 0) == nil else { return [] }
        var values = StatementText.Values(text, mysql: mysql)
        var fields: [Field] = []
        var isAfterSentence = AfterSentence(text, sentences)
        var next = 0
        while case let at = text.first(of: separators, from: next), at < text.count {
            next = at + 1
            let isArrow = text.bytes[at] == Ascii.equals
            if isArrow, text[at + 1] != Ascii.greater { continue }
            guard let name = kind(text, at), let field = field(text, isArrow ? at + 2 : at + 1, name.isQuery) else { continue }
            if name.isQuery {
                guard values.isStatement(field.from) else { continue }
                if isAfterSentence(fields.last?.to ?? 0, name.start) { break }
            }
            fields.append(field)
            next = max(next, field.to)
        }
        guard fields.contains(where: \.isQuery) else { return [] }
        for field in fields where field.from < field.to {
            if field.isQuery {
                // each one on its own: a quote that never closes would be looked for in the rest of the text, for each of them
                let query = Bytes(Array(text.bytes[field.from..<field.to]))
                var its = StatementText.Values(query, mysql: mysql)
                _ = its.read(from: 0, to: query.count)
                for value in its.found { values.cover(field.from + value.lowerBound, field.from + value.upperBound) }
            } else if Reader(text, field.from).afterSpaces.at < field.to {
                values.cover(field.from, field.to)
            }
        }
        return values.found
    }

    private static func mayHaveOne(_ text: Bytes) -> Bool {
        var at = text.first(of: initials, from: 0)
        while at < text.count {
            if names.contains(where: { text.hasWord($0, at: at) }) { return true }
            at = text.first(of: initials, from: at + 1)
        }
        return false
    }

    /// Whether the name before the colon is the one of a query, and where it starts, or `nil` when it is not of its parameters
    /// either. It has the same quote on both sides, with as many backslashes, or none.
    private static func kind(_ text: Bytes, _ colon: Int) -> (isQuery: Bool, start: Int)? {
        var end = colon
        for _ in 0..<4 {
            guard let size = text.plainSpaceSize(before: end) else { break }
            end -= size
        }
        var last = end
        if let byte = text[end - 1], Ascii.isQuote(byte) {
            last -= 1
            while text[last - 1] == Ascii.backslash { last -= 1 }
        }
        var first = last
        while last - first < longest, let byte = text[first - 1], letters.has[Int(byte)] { first -= 1 }
        let open = first - (end - last)
        guard first < last, open >= 0, text.bytes[open..<first] == text.bytes[last..<end] else { return nil }
        guard open == 0 || beforeName.has[Int(text.bytes[open - 1])] || text.plainSpaceSize(before: open) != nil else { return nil }
        let name = String(decoding: text.bytes[first..<last], as: UTF8.self)
        return QueryLog.isField(name) ? (true, max(open - 1, 0)) : QueryLog.isBind(name) ? (false, max(open - 1, 0)) : nil
    }

    /// What is inside the quotes or the pair of brackets, or a number.
    private static func field(_ text: Bytes, _ after: Int, _ isQuery: Bool) -> Field? {
        var reader = Reader(text, after)
        _ = reader.spaces(0...20)
        let start = reader.at
        if text.has(Bytes.redacted, at: start) { return nil }
        let quote = text.skip(backslash, from: start)
        if let byte = text[quote], Ascii.isQuote(byte) || byte == Ascii.backtick {
            if text.has(Bytes.redacted, at: quote + 1) { return nil }
            let end = ObjectText.closingQuote(text.bytes, start, quote).map { $0 - (quote + 1 - start) } ?? text.count
            return Field(isQuery: isQuery, from: quote + 1, to: end)
        }
        guard !isQuery, let byte = text[start] else { return nil }
        if Ascii.opensGroup(byte) {
            let end = ObjectText.endOfGroup(text.bytes, start)
            let isClosed = text[end - 1] == Ascii.closeBracket || text[end - 1] == Ascii.closeBrace
            return Field(isQuery: false, from: start + 1, to: max(isClosed ? end - 1 : end, start + 1))
        }
        let digits = byte == Ascii.hyphen ? start + 1 : start
        guard let digit = text[digits], Ascii.isDigit(digit) else { return nil }
        return Field(isQuery: false, from: start, to: text.skip(number, from: digits))
    }

    private static let knex = Array("__knexQueryUid".utf8)
    private static let names = ["sql", "query", "statement", "raw"].map { Array($0.utf8) }
    private static let initials = ByteSet("sqrSQR")
    private static let opens = ByteSet("{[")
    private static let separators = ByteSet(":=")
    private static let beforeName = ByteSet(",{([")
    private static let backslash = ByteSet("\\")
    private static let letters = ByteSet("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
    private static let number = ByteSet("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789.")
    /// `replacements`, and one more to know that a name is longer.
    private static let longest = 13
}
