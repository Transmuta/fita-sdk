import Foundation

/// The values the app wrote by hand in a statement that a library repeats in its error, or a log beside it
/// (`statements_about`, in `contract/driver_text.json`): `[SQL: select … where email = '…']`. The statement stays and
/// its values go. They are looked for only inside a statement, one kind of library at a time.
enum StatementText {
    /// Each kind of library, in the contract's order: the values in the text as the one before left it.
    static let kinds: [@Sendable (Bytes) -> [Range<Int>]] = Written.all.map { kind in { kind.values($0) } } + [beforeDash]

    /// What comes before a statement, and what may come after it. A line break may be written as `\n`.
    private struct Written: Sendable {
        let start: [UInt8]
        /// None: it goes to the end of the text, and only when it is a statement.
        let ends: [[UInt8]]

        init(_ start: String, _ ends: String...) {
            self.start = Array(start.utf8)
            self.ends = ends.map { Array($0.utf8) }
        }

        static let all = [
            Written("[SQL: ", "]\n", "]\\n"),
            Written("Failed query: ", "\nparams: ", "\\nparams: "),
            Written("### SQL: ", "\n###", "\\n###"),
            Written(":\n"),
            Written(":\\n"),
        ]

        func values(_ text: Bytes) -> [Range<Int>] {
            var values = Values(text)
            var next = 0
            while let at = text.find(start, from: next) {
                next = at + start.count
                // what SQLite did not understand may not even start as a statement
                guard !ends.isEmpty || values.isStatement(next) || text.has(syntaxError, before: at) else { continue }
                next = values.read(from: next, to: text.first(of: ends, from: next) ?? text.count)
            }
            return values.found
        }
    }

    private static let syntaxError = Array("\": syntax error".utf8)

    // MARK: - Between brackets

    private static let sql = Array("SQL ".utf8)
    private static let executing = Array("executing SQL ".utf8)
    private static let grammar = Array("SQL grammar ".utf8)
    private static let another = Array("] ".utf8)

    /// Spring's `SQL […]` and `bad SQL grammar […]`, and Hibernate's `[ERROR: …] [select …]`.
    static func inBrackets(_ text: Bytes) -> [Range<Int>] {
        var values = Values(text)
        var next = 0
        while let open = text.find([Ascii.openBracket], from: next) {
            next = open + 1
            guard text[open - 1] == Ascii.space else { continue }
            let opens =
                text.has(grammar, before: open) || (text.has(sql, before: open) && !text.has(executing, before: open))
                || (text.has(another, before: open) && values.isStatement(next))
            if opens { next = values.read(from: next, to: text.count, .bracket) }
        }
        return values.found
    }

    // MARK: - Before a dash

    private static let dash = Array(" - ".utf8)

    /// knex's `insert into … values ('ana') - duplicate key …`, anywhere in the text.
    @Sendable private static func beforeDash(_ text: Bytes) -> [Range<Int>] {
        guard text.find(dash, from: 0) != nil else { return [] }
        var values = Values(text)
        var frames = Frames()
        var near = Near.next(text, from: 0)
        var first = FirstWord.next(text, from: 0)
        var at = 0
        while at < text.count {
            let end = frames.next(text, from: at)
            guard let last = text.last(dash, from: at, to: end) else {
                at = end + 1
                continue
            }
            if let found = near, found.start < at { near = Near.next(text, from: at) }
            // with the database's word that it is a statement, its first word is enough, or the wrong one
            let sure = near.flatMap { $0.start <= last ? $0 : nil }
            var start = sure.flatMap { FirstWord.whole(text, $0.word, from: at, to: $0.start) } ?? last
            if first < at { first = FirstWord.next(text, from: at) }
            while first < start {
                if FirstWord.starts(text, first), sure != nil || values.isStatement(first, before: last) {
                    start = first
                } else {
                    first = FirstWord.next(text, from: first + 1)
                }
            }
            at = end + 1
            if start < last { at = max(at, values.read(from: start, to: last, .dash)) }
        }
        return values.found
    }

    /// The first line of the stack, or another one: what the driver said ends before it.
    private struct Frames {
        private static let at = Array("at ".utf8)
        private var breaks = Breaks()
        private var found = -1

        mutating func next(_ text: Bytes, from: Int) -> Int {
            if found >= from { return found }
            var next = from
            while let line = breaks.from(next, text) {
                next = line.lowerBound + 1
                var end = line.upperBound
                var spaces = 0
                while spaces <= most, case let size = text.plainSpace(end), size > 0 {
                    end += size
                    spaces += 1
                }
                if 1...most ~= spaces, text.has(Frames.at, at: end) {
                    found = line.lowerBound
                    return found
                }
            }
            found = text.count
            return found
        }
    }

    /// A ` - ` with ` near "word` after it, on the same line and with no quote between them: a database that did not
    /// understand the statement repeats it from the word that is wrong.
    private struct Near {
        let start: Int
        let word: [UInt8]

        private static let mark = Array(" near ".utf8)
        private static let stops = ByteSet("\n'\"")
        private static let far = 250

        /// Each piece between two quotes is read once.
        static func next(_ text: Bytes, from: Int) -> Near? {
            var dash = text.find(StatementText.dash, from: from)
            while let start = dash {
                let end = text.first(of: stops, from: start)
                guard let stop = text[end] else { return nil }
                let near = (text[end - 1] == Ascii.backslash ? end - 1 : end) - mark.count
                if stop != Ascii.newline, near > start, text.has(mark, at: near) {
                    let nearest = max(start, text.back(from: near, far))
                    if let start = text.find(StatementText.dash, from: nearest), start + 2 <= near {
                        let to = min(text.skip(letters, from: end + 1), end + 1 + 100)
                        return Near(start: start, word: Array(text.bytes[(end + 1)..<to]))
                    }
                }
                dash = text.find(StatementText.dash, from: end)
            }
            return nil
        }
    }

    /// The first word of a statement, with a space after it.
    private enum FirstWord {
        /// By the first letter, of 32 at most: a small one and the capital one have the same place.
        private static let words: [[[UInt8]]] = {
            var words = [[[UInt8]]](repeating: [], count: 32)
            for word in ["insert", "replace", "merge", "update", "delete", "with", "call", "create", "alter", "select"] {
                let bytes = Array(word.utf8)
                words[Int(bytes[0] & 0x1F)].append(bytes)
            }
            return words
        }()
        private static let initials = ByteSet("irmudwcasIRMUDWCAS")

        /// The next one, or the end of the text.
        static func next(_ text: Bytes, from: Int) -> Int {
            var at = text.first(of: initials, from: from)
            while at < text.count {
                for word in words[Int(text.bytes[at] & 0x1F)] where text.hasWord(word, at: at) {
                    if text.space(at + word.count) > 0 { return at }
                }
                at = text.first(of: initials, from: at + 1)
            }
            return at
        }

        /// Whether what comes before is not of the same word. The `n` of a `\n` is not.
        static func starts(_ text: Bytes, _ at: Int) -> Bool {
            guard let before = text[at - 1], inValue.has[Int(before)] else { return true }
            return text[at - 2] == Ascii.backslash && written.has[Int(before)]
        }

        /// The first place a word is a whole one, from there to there.
        static func whole(_ text: Bytes, _ word: [UInt8], from: Int, to: Int) -> Int? {
            var next = from
            while let at = text.find(word, from: next, to: to) {
                let end = at + word.count
                if starts(text, at), end == to || !inValue.has[Int(text.bytes[end])] { return at }
                next = at + 1
            }
            return nil
        }
    }

    // MARK: - The values

    /// The values found in the statements of a text, in order.
    private struct Values {
        /// Where a value that never closes ends.
        enum Unclosed {
            /// The end of the text.
            case text
            /// The last bracket: what the database said stays. The values go up to the one that closes, too.
            case bracket
            /// The dash.
            case dash
        }

        let text: Bytes
        var found: [Range<Int>] = []
        private var shape: StatementShape

        init(_ text: Bytes) {
            self.text = text
            shape = StatementShape(text)
        }

        /// Whether a statement starts there. The table of a `select` comes `before` what follows the statement.
        mutating func isStatement(_ at: Int, before: Int? = nil) -> Bool {
            shape.starts(at, before: before ?? text.count)
        }

        /// The ones that start before `end`: the last may end after it. Says where it stopped.
        mutating func read(from start: Int, to end: Int, _ unclosed: Unclosed = .text) -> Int {
            var depth = 1
            var at = start
            while at < end {
                switch Piece.starts[Int(text.bytes[at])] {
                case .other: at += 1
                case .quote: at = readQuoted(at, end, unclosed)
                case .open:
                    depth += 1
                    at += 1
                case .close:
                    depth -= 1
                    at += 1
                    if depth == 0, unclosed == .bracket { return at }
                case .backslash: at += max(text.space(at), 1)
                case .dollar: at = readDollar(at, end, unclosed)
                case .placeholder:
                    // `a[1:3]`
                    if text[at] == Ascii.colon, at > start, inValue.has[Int(text.bytes[at - 1])], isDigit(at + 1) {
                        at = cover(at + 1, numberEnd(at + 1))
                    } else {
                        at = text.skip(.digits, from: at + 1)
                    }
                case .number: at = isNumber(at) ? cover(at, numberEnd(at)) : at + 1
                case .hash: at = isNumber(at + 1) ? cover(at + 1, numberEnd(at + 1)) : wordEnd(at)
                case .word: at = wordEnd(at)
                }
            }
            return max(end, found.last?.upperBound ?? 0)
        }

        private mutating func cover(_ from: Int, _ to: Int) -> Int {
            found.append(from..<to)
            return to
        }

        private func isDigit(_ at: Int) -> Bool { text[at].map(Ascii.isDigit) ?? false }

        /// A digit, or a dot and one.
        private func isNumber(_ at: Int) -> Bool { isDigit(at) || (text[at] == Ascii.dot && isDigit(at + 1)) }

        /// `1.5`, `0xFF`, `1e-5`.
        private func numberEnd(_ at: Int) -> Int {
            let end = text.skip(number, from: at)
            guard text.bytes[end - 1] | 0x20 == 0x65, !(text[at] == 0x30 && text.bytes[at + 1] | 0x20 == 0x78) else { return end }
            guard text[end] == 0x2B || text[end] == 0x2D, isDigit(end + 1) else { return end }
            return text.skip(.digits, from: end + 1)
        }

        /// A word, whose digits stay, and those of what comes after its dot: `users.2fa`.
        private func wordEnd(_ at: Int) -> Int {
            let end = text.skip(inWord, from: at + 1)
            return text[end] == Ascii.dot && isDigit(end + 1) ? text.skip(letters, or: .digits, from: end + 1) : end
        }

        /// `$1`, `$$ana$$`, `$tag$ana$tag$`, or a word.
        private mutating func readDollar(_ at: Int, _ end: Int, _ unclosed: Unclosed) -> Int {
            var close = at + 1
            if let next = text[close], !Ascii.isDigit(next) { close = text.skip(inValue, from: close) }
            if text[close] != Ascii.dollar {
                if close == at + 1, isDigit(close) { return text.skip(.digits, from: close) }
                let word = wordEnd(at)
                guard word > at + 1, text[word - 1] == Ascii.dollar else { return word }
                close = word - 1
            }
            let from = close + 1
            let to = text.find(Array(text.bytes[at..<from]), from: from).map { $0 + from - at }
            return cover(at, to ?? ending(from, end, unclosed))
        }

        private func ending(_ from: Int, _ end: Int, _ unclosed: Unclosed) -> Int {
            switch unclosed {
            case .text: return text.count
            case .dash: return from <= end ? end : text.count
            case .bracket: return lastBracket(from)
            }
        }

        /// The value of the quote at `open`. Says what comes after it.
        private mutating func readQuoted(_ open: Int, _ last: Int, _ unclosed: Unclosed) -> Int {
            let from = open + 1
            let quote = text.bytes[open]
            var end = quote == Ascii.apostrophe ? singleEnd(from) : text.find(doubleEnd(open), from: from) ?? text.count
            if end >= text.count {
                // the quote that ends a `debugDescription`, with nothing after it, opens no value
                if text.first(of: inValue, from: from) >= text.count { return text.count }
                end = ending(from, last, unclosed)
            }
            if end > from, quote == Ascii.apostrophe || !text.isName(from, end) { found.append(from..<end) }
            if text[end] == Ascii.backslash, text[end + 1] == Ascii.quote { end += 1 }
            return text[end] == quote ? end + 1 : end
        }

        private func doubleEnd(_ open: Int) -> [UInt8] {
            text[open - 1] == Ascii.backslash ? [Ascii.backslash, Ascii.quote] : [Ascii.quote]
        }

        /// `''` and `\'` are part of the value, and so is the quote of `'O'Brien'`, which nobody escaped.
        private func singleEnd(_ from: Int) -> Int {
            var at = text.first(of: stop, from: from)
            while let byte = text[at] {
                let next = text[at + 1]
                if byte == Ascii.backslash || next == Ascii.apostrophe {
                    at += 2
                } else if let next, inValue.has[Int(next)] {
                    at += 1
                } else {
                    return at
                }
                at = text.first(of: stop, from: at)
            }
            return text.count
        }

        /// For a quote that never closes: the statement goes up to the last bracket, and what the database said stays.
        private func lastBracket(_ from: Int) -> Int {
            // in a text that was cut, the bracket may be the value's
            if text.has(cut, before: text.count) { return text.count }
            guard let at = text.last(close, from: from, to: text.count) ?? text.last([Ascii.closeBracket], from: from, to: text.count)
            else { return text.count }
            let isHidden = text.has(Bytes.redacted, at: from) && at == from + Bytes.redacted.count - 1
            return isHidden ? text.count : at
        }
    }

    /// What each byte starts, in a statement.
    private enum Piece {
        case other, quote, open, close, backslash, dollar, placeholder, number, hash, word

        static let starts: [Piece] = (0...255).map { byte in
            switch UInt8(byte) {
            case Ascii.quote, Ascii.apostrophe: return .quote
            case Ascii.openBracket: return .open
            case Ascii.closeBracket: return .close
            case Ascii.backslash: return .backslash
            case Ascii.dollar: return .dollar
            case Ascii.colon, 0x3F: return .placeholder
            case Ascii.dot, 0x30...0x39: return .number
            case 0x23: return .hash
            case 0x40: return .word
            case let other: return inValue.has[Int(other)] ? .word : .other
            }
        }
    }

    private static let stop = ByteSet("'\\")
    private static let close = Array("]; ".utf8)
    private static let cut = Array("…".utf8)
    private static let alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_"
    private static let letters = ByteSet(alphabet)
    private static let number = ByteSet(alphabet + "0123456789.")
    /// ASCII letters, digits, `_` and what is not ASCII.
    private static let inValue = ByteSet(alphabet + "0123456789", notASCII: true)
    private static let inWord = ByteSet(alphabet + "0123456789$@#", notASCII: true)
    /// The letters of a space written out: `\n`.
    private static let written = ByteSet("nrt")
    /// The spaces there may be in a row.
    private static let most = 20
}
