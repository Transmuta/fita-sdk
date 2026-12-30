import Foundation

/// The values the app wrote by hand in a statement that a library repeats in its error, or a log beside it
/// (`statements_about`, in `contract/driver_text.json`): `[SQL: select … where email = '…']`. The statement stays and
/// its values go. They are looked for only inside a statement, one kind of library at a time.
enum StatementText {
    /// Each kind of library, in the contract's order: the values in the text as the one before left it. In MySQL,
    /// what is between double quotes is one, and never a name.
    static let kinds: [Kind] =
        Written.all.map { kind -> Kind in { @Sendable text, mysql, sentences in kind.values(text, mysql: mysql, sentences) } }
        + [{ @Sendable text, mysql, sentences in beforeError(text, mysql: mysql, sentences) }, inBrackets]

    typealias Kind = @Sendable (Bytes, Bool, Sentences?) -> [Range<Int>]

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

        func values(_ text: Bytes, mysql: Bool, _ sentences: Sentences?) -> [Range<Int>] {
            var values = Values(text, mysql: mysql)
            var isAfterSentence = AfterSentence(text, sentences)
            var next = 0
            var last = 0
            while let at = text.find(start, from: next) {
                if isAfterSentence(last, at) { break }
                defer { last = next }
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
    @Sendable private static func inBrackets(_ text: Bytes, _ mysql: Bool, _ sentences: Sentences?) -> [Range<Int>] {
        var values = Values(text, mysql: mysql)
        var isAfterSentence = AfterSentence(text, sentences)
        var next = 0
        var last = 0
        while let open = text.find([Ascii.openBracket], from: next) {
            next = open + 1
            guard text[open - 1] == Ascii.space else { continue }
            let opens =
                text.has(grammar, before: open) || (text.has(sql, before: open) && !text.has(executing, before: open))
                || (text.has(another, before: open) && values.isStatement(next))
            guard opens else { continue }
            if isAfterSentence(last, open) { break }
            next = values.read(from: next, to: text.count, .bracket)
            last = next
        }
        return values.found
    }

    // MARK: - Before an error

    private static let dash = Array(" - ".utf8)

    /// knex's `insert into … values ('ana') - duplicate key …`, anywhere in the text, and the same with a colon in the
    /// place of the dash when what comes after it is a database's error. The statement ends at the last of them, or at the
    /// colon when there is one, which is surer: with `toLast`, at the last one always, for a value may have the other.
    static func beforeError(_ text: Bytes, mysql: Bool, _ sentences: Sentences? = nil, toLast: Bool = false) -> [Range<Int>] {
        var error = said(text, from: 0)
        guard error < text.count || text.find(dash, from: 0) != nil else { return [] }
        var values = Values(text, mysql: mysql)
        var isAfterSentence = AfterSentence(text, sentences)
        var frames = Frames()
        var near = Near.next(text, from: 0)
        var first = FirstWord.next(text, from: 0)
        var at = 0
        while at < text.count {
            let end = frames.next(text, from: at)
            let dash = text.last(dash, from: at, to: end) ?? -1
            var colon = -1
            while error < end {
                if error >= at { colon = error }
                error = said(text, from: error + 1)
            }
            let last = max(dash, colon)
            guard last >= at else {
                at = end + 1
                continue
            }
            if let found = near, found.start < at { near = Near.next(text, from: at) }
            // with the database's word that it is a statement, its first word is enough, or the wrong one
            let nearest = near.flatMap { $0.start <= last ? $0 : nil }
            let isSure = nearest.map { text.has(StatementText.dash, at: $0.start) } ?? false
            var start = nearest.flatMap { FirstWord.whole(text, $0.word, from: at, to: $0.start) } ?? last
            if first < at { first = FirstWord.next(text, from: at) }
            while first < start {
                if FirstWord.starts(text, first), isSure || values.isStatement(first, before: last) {
                    start = first
                } else {
                    first = FirstWord.next(text, from: first + 1)
                }
            }
            if start < last, isAfterSentence(at, start) { break }
            at = end + 1
            let stop = toLast || colon <= start ? last : colon
            if start < last { at = max(at, values.read(from: start, to: stop, .stop)) }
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

    /// A ` - `, or a colon and an error, with ` near "word` after it, on the same line and with no quote between them: a database that did not
    /// understand the statement repeats it from the word that is wrong.
    private struct Near {
        let start: Int
        let word: [UInt8]

        private static let mark = Array(" near ".utf8)
        private static let stops = ByteSet("\n'\"")
        private static let far = 250

        /// Each piece between two quotes is read once.
        static func next(_ text: Bytes, from: Int) -> Near? {
            var next = opening(text, from: from)
            while next < text.count {
                let start = next
                let end = text.first(of: stops, from: start)
                guard let stop = text[end] else { return nil }
                let near = (text[end - 1] == Ascii.backslash ? end - 1 : end) - mark.count
                if stop != Ascii.newline, near > start, text.has(mark, at: near) {
                    let nearest = max(start, text.back(from: near, far))
                    let start = opening(text, from: nearest)
                    if start < near {
                        let to = min(text.skip(letters, from: end + 1), end + 1 + 100)
                        return Near(start: start, word: Array(text.bytes[(end + 1)..<to]))
                    }
                }
                next = opening(text, from: end)
            }
            return nil
        }

        /// ` - `, or `: ` and how an error starts.
        private static func opening(_ text: Bytes, from: Int) -> Int {
            var next = from
            while true {
                next = text.first(of: signs, from: next)
                guard next < text.count else { return next }
                if text.has(StatementText.dash, at: next) { return next }
                var reader = Reader(text, next)
                if reader.take(": ") {
                    if reader.take("ERROR") || reader.take("pq: ") || reader.take("near ") { return next }
                    if reader.take("Error "), reader.take(.digits, 1...1) { return next }
                }
                next += 1
            }
        }

        private static let signs = ByteSet(" :")
    }

    // MARK: - What says that the statement is over

    /// Where what Go puts between the statement and the error is: `insert …: Error 1062 (23000): Duplicate entry …`. Or
    /// the end of the text.
    static func said(_ text: Bytes, from: Int) -> Int {
        var next = from
        while let at = text.find(Bytes.colonSpace, from: next) {
            if isError(Reader(text, at + 2)) { return at }
            next = at + 1
        }
        return text.count
    }

    private static func isError(_ start: Reader) -> Bool {
        var reader = start
        switch start.text[start.at] {
        case 0x45:
            if reader.take("ERROR: ") { return true }
            if reader.take("ERROR ") { return reader.take(.digits, 4...4) && reader.take(" ") }
            guard reader.take("Error "), reader.take(.digits, 4...4) else { return false }
            return reader.take(": ") || (reader.take(" (") && reader.take(name, 5...5) && reader.take("): "))
        case 0x70: return reader.take("pq: ")
        case 0x53: return reader.take("SQLSTATE[") || reader.take("SQL logic error")
        case 0x6E:
            return reader.take("near \"") || reader.take("no such table: ") || reader.take("no such column: ")
        case 0x55, 0x4E, 0x43, 0x46:
            let isKind = reader.take("UNIQUE") || reader.take("NOT NULL") || reader.take("CHECK") || reader.take("FOREIGN KEY")
            return isKind && reader.take(" constraint failed")
        default: return false
        }
    }

    /// Where a ` - ` that is not of a subtraction (`a - b and`) is, or the end of the text.
    static func saidByDash(_ text: Bytes, from: Int) -> Int {
        var next = from
        while let at = text.find(dash, from: next) {
            if let first = text[at + dash.count], letters.has[Int(first)], first != 0x5F, !isOperand(text, at + dash.count) { return at }
            next = at + 1
        }
        return text.count
    }

    /// Whether what comes after the dash goes on as a statement does: `b,`, `b and`, or the end.
    private static func isOperand(_ text: Bytes, _ at: Int) -> Bool {
        let end = text.skip(operand, from: at)
        let next = Reader(text, end).afterSpaces
        guard let sign = text[next.at] else { return true }
        if afterOperand.has[Int(sign)] || next.isWord(goesOn) { return true }
        return (at + 1..<end).contains { Reader(text, $0).isWord(goesOn) }
    }

    /// Where the query was called from, in the next line: `↳ app/models/user.rb:12`. And the stack. Or the end of the text.
    /// The `breaks` are the same ones from call to call, for each kind of break to be looked for once.
    static func caller(_ text: Bytes, from: Int, _ breaks: inout Breaks) -> Int {
        var next = from
        while let line = breaks.from(next, text) {
            var reader = Reader(text, line.upperBound)
            let isIndented = reader.spaces(1...most)
            if reader.take("\u{21B3}") || (isIndented && reader.take("at ")) { return line.lowerBound }
            next = line.lowerBound + 1
        }
        return text.count
    }

    /// The first word of a statement, with a space after it.
    enum FirstWord {
        /// By the first letter, of 32 at most: a small one and the capital one have the same place.
        private static let words: [[[UInt8]]] = {
            var words = [[[UInt8]]](repeating: [], count: 32)
            for word in ["insert", "replace", "merge", "update", "delete", "with", "do", "call", "create", "alter", "select"] {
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
        fileprivate static func starts(_ text: Bytes, _ at: Int) -> Bool {
            guard text.isIn(inValue, before: at), let before = text[at - 1] else { return true }
            return text[at - 2] == Ascii.backslash && written.has[Int(before)]
        }

        /// The first place a word is a whole one, from there to there.
        fileprivate static func whole(_ text: Bytes, _ word: [UInt8], from: Int, to: Int) -> Int? {
            var next = from
            while let at = text.find(word, from: next, to: to) {
                let end = at + word.count
                if starts(text, at), end == to || !text.isIn(inValue, at: end) { return at }
                next = at + 1
            }
            return nil
        }
    }

    // MARK: - The values

    /// The values found in the statements of a text, in order.
    struct Values {
        /// Where a value that never closes ends.
        enum Unclosed {
            /// The end of the text.
            case text
            /// The last bracket: what the database said stays. The values go up to the one that closes, too.
            case bracket
            /// Where the statement does.
            case stop
        }

        /// What else is known of how the values are written.
        struct How {
            /// The log of a query: its parameters come after it, and how long it took stays.
            var isLog = false
            /// The library writes its values between double quotes, unless its names are: where the table is between them.
            var hasTexts = false
            /// Where the statement starts, when it is read from further on.
            var start: Int?
        }

        let text: Bytes
        var found: [Range<Int>] = []
        /// What is between double quotes is a text, and never a name.
        private let mysql: Bool
        /// The same in the statement being read, where the name of its first table is between backticks too.
        private var areTexts = false
        private var shape: StatementShape
        private var placeholder = Search()

        init(_ text: Bytes, mysql: Bool = false) {
            self.text = text
            self.mysql = mysql
            shape = StatementShape(text)
        }

        /// Whether a statement starts there. The table of a `select` comes `before` what follows the statement.
        mutating func isStatement(_ at: Int, before: Int? = nil) -> Bool {
            shape.starts(at, before: before ?? text.count)
        }

        /// The ones that start before `end`: the last may end after it. Says where it stopped.
        mutating func read(from start: Int, to end: Int, _ unclosed: Unclosed = .text, _ how: How = How()) -> Int {
            let isLog = how.isLog
            areTexts = mysql
            if !mysql {
                let table = shape.table(from: how.start ?? start)
                let quote = table.at < end ? table.quote : nil
                areTexts = quote == Ascii.backtick || (how.hasTexts && quote != Ascii.quote)
            }
            var depth = 1
            var at = start
            while at < end {
                switch Piece.starts[Int(text.bytes[at])] {
                case .other: at += 1
                case .quote: at = readQuoted(at, end, unclosed)
                case .brace: at = isLog && opensParameters(at) ? readParameters(at) : at + 1
                case .open:
                    if isLog, opensParameters(at) || isLabelled(at, how.start ?? start) {
                        at = readParameters(at)
                        continue
                    }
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
                    if text[at] == Ascii.colon, at > start, text.isIn(inValue, before: at), isDigit(at + 1) {
                        at = cover(at + 1, numberEnd(at + 1))
                    } else {
                        at = text.skip(.digits, from: at + 1)
                    }
                case .number:
                    if isLog, let end = tookEnd(at) {
                        at = end
                    } else {
                        at = isNumber(at) ? cover(at, numberEnd(at)) : at + 1
                    }
                case .hash: at = isNumber(at + 1) ? cover(at + 1, numberEnd(at + 1)) : wordEnd(at)
                case .word: at = wordEnd(at)
                // the whole of it: its second byte would look like a letter
                case .wide: at = Ascii.spaceSize(text.bytes, at) > 0 ? at + Ascii.spaceSize(text.bytes, at) : wordEnd(at)
                }
            }
            return max(end, at)
        }

        /// Hides everything between two places. Says the last one.
        @discardableResult
        mutating func cover(_ from: Int, _ to: Int) -> Int {
            if to > from { found.append(from..<to) }
            return to
        }

        /// The list or the object with the parameters: ` [["email", "ana"]]`, ` ["ana", 7]`, ` {"bindings": […]}`. A name
        /// of SQL Server is between brackets too, and starts with a letter: `from [users]`.
        private func opensParameters(_ at: Int) -> Bool {
            guard text.plainSpaceSize(before: at) != nil else { return false }
            var reader = Reader(text, at + 1)
            _ = reader.spaces(0...most)
            let first = text[reader.at] == Ascii.backslash ? reader.at + 1 : reader.at
            guard let byte = text[first] else { return false }
            if Ascii.isQuote(byte) { return true }
            if text.bytes[at] == Ascii.openBrace { return false }
            return byte == Ascii.backtick || (first == reader.at && opensParameter.has[Int(byte)])
                || reader.isWord(["nil", "null", "none", "true", "false"])
        }

        /// What a mobile app writes before the list, whose values may have no quotes: `… = ? args: [ana, 41]`.
        private mutating func isLabelled(_ open: Int, _ start: Int) -> Bool {
            var at = open
            func skipSpaces() { for _ in 0..<2 { at -= text.plainSpaceSize(before: at) ?? 0 } }
            skipSpaces()
            if text[at - 1] == Ascii.greater, text[at - 2] == Ascii.equals {
                at -= 2
            } else if text[at - 1] == Ascii.colon || text[at - 1] == Ascii.equals {
                at -= 1
            }
            skipSpaces()
            guard labels.contains(where: { at - $0.count > start && text.startsWord(at - $0.count) && text.hasWord($0, at: at - $0.count) })
            else { return false }
            return placeholder.next(start) { [text] in text.placeholder(from: $0) } < open
        }

        /// Hides the parameters that open there, up to what closes the last of them in the line, or in the text for the ones
        /// written in more than one. Past the end of the statement too: what looks like one may be in a parameter.
        private mutating func readParameters(_ open: Int) -> Int {
            let from = open + 1
            let close = text.bytes[open] == Ascii.openBracket ? Ascii.closeBracket : Ascii.closeBrace
            let line = text.plainSpace(from) > 0 ? text.count : text.find([Ascii.newline], from: from) ?? text.count
            return min(cover(from, text.last([close], from: from, to: line) ?? line) + 1, text.count)
        }

        /// The end of how long the query took, `5.1ms`, which is no value of it.
        private func tookEnd(_ at: Int) -> Int? {
            var reader = Reader(text, at)
            guard reader.take(.digits, 1...Int.max) else { return nil }
            if text[reader.at] == Ascii.dot, isDigit(reader.at + 1) { reader.at = text.skip(.digits, from: reader.at + 1) }
            // the two are not the same letter
            _ = reader.take("m") || reader.take("n") || reader.take("u") || reader.take("\u{B5}") || reader.take("\u{3BC}")
            guard reader.take("s"), !text.isIn(inValue, at: reader.at) else { return nil }
            return reader.at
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
            let end = text.skipWord(inWord, from: at + 1)
            return text[end] == Ascii.dot && isDigit(end + 1) ? text.skip(letters, or: .digits, from: end + 1) : end
        }

        /// `$1`, `$$ana$$`, `$tag$ana$tag$`, or a word.
        private mutating func readDollar(_ at: Int, _ end: Int, _ unclosed: Unclosed) -> Int {
            var close = at + 1
            if let next = text[close], !Ascii.isDigit(next) { close = text.skipWord(inValue, from: close) }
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
            case .stop: return from <= end ? end : text.count
            case .bracket: return lastBracket(from)
            }
        }

        /// The value of the quote at `open`. Says what comes after it.
        private mutating func readQuoted(_ open: Int, _ last: Int, _ unclosed: Unclosed) -> Int {
            let from = open + 1
            let quote = text.bytes[open]
            let isText = areTexts || quote == Ascii.apostrophe
            let isEscaped = quote == Ascii.quote && text[open - 1] == Ascii.backslash
            var end = isEscaped ? escapedEnd(open, isText) : isText ? valueEnd(from, quote) : text.find([quote], from: from) ?? text.count
            if end >= text.count {
                // the quote that ends a `debugDescription`, with nothing after it, opens no value
                if !text.hasAny(inValue, from: from) { return text.count }
                end = ending(from, last, unclosed)
            }
            if isText || !text.isName(from, end) { cover(from, end) }
            if isEscaped { end = text.skip(backslash, from: end) }
            return text[end] == quote ? end + 1 : end
        }

        /// Where the value of the `\"` at `open` ends, before the backslashes of the one that closes it.
        private func escapedEnd(_ open: Int, _ isText: Bool) -> Int {
            let from = open + 1
            if isText {
                // in a JSON, a quote of the value has more backslashes than the one that ends it
                var mark = open
                while text[mark - 1] == Ascii.backslash { mark -= 1 }
                return ObjectText.closingQuote(text.bytes, mark, open).map { $0 - (from - mark) } ?? text.count
            }
            guard var end = text.find([Ascii.backslash, Ascii.quote], from: from) else { return text.count }
            while end > from, text[end - 1] == Ascii.backslash { end -= 1 }
            return end
        }

        /// `''` and `\'` are part of the value, and so is the quote of `'O'Brien'`, which nobody escaped.
        private func valueEnd(_ from: Int, _ quote: UInt8) -> Int {
            if isEscapeMark(from, quote) { return from + 1 }
            let stop = quote == Ascii.apostrophe ? singleStop : doubleStop
            var at = text.first(of: stop, from: from)
            while let byte = text[at] {
                let next = text[at + 1]
                if byte == Ascii.backslash || next == quote {
                    at += 2
                } else if text.isIn(inValue, at: at + 1) {
                    at += 1
                } else {
                    return at
                }
                at = text.first(of: stop, from: at)
            }
            return text.count
        }

        /// `like '%a%' escape '\'`: right after that word, the backslash is the whole value, and escapes no quote.
        private func isEscapeMark(_ from: Int, _ quote: UInt8) -> Bool {
            guard text[from] == Ascii.backslash, text[from + 1] == quote, text[from + 2] != quote else { return false }
            var at = from - 1
            var spaces = 0
            while spaces < most, case let size = text.spaceSize(before: at), size > 0 {
                at -= size
                spaces += 1
            }
            let start = at - escape.count
            return text.hasWord(escape, at: start) && text.startsWord(start) && text[start - 1] != Ascii.dollar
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
        case other, quote, brace, open, close, backslash, dollar, placeholder, number, hash, word, wide

        static let starts: [Piece] = (0...255).map { byte in
            switch UInt8(byte) {
            case Ascii.quote, Ascii.apostrophe: return .quote
            case Ascii.openBrace: return .brace
            case Ascii.openBracket: return .open
            case Ascii.closeBracket: return .close
            case Ascii.backslash: return .backslash
            case Ascii.dollar: return .dollar
            case Ascii.colon, 0x3F: return .placeholder
            case Ascii.dot, 0x30...0x39: return .number
            case 0x23: return .hash
            case 0x40: return .word
            case 0x80...: return .wide
            case let other: return inValue.has[Int(other)] ? .word : .other
            }
        }
    }

    private static let labels = ["args", "bindargs", "arguments", "params", "parameters", "bindings"].map { Array($0.utf8) }
    private static let escape = Array("escape".utf8)
    private static let singleStop = ByteSet("'\\")
    private static let doubleStop = ByteSet("\"\\")
    /// What a parameter starts with, besides a quote.
    private static let opensParameter = ByteSet("0123456789[{(<~%#-")
    private static let operand = ByteSet(alphabet + "0123456789.\"$?:")
    private static let afterOperand = ByteSet(",)=<>;+*/|-")
    private static let goesOn: [StaticString] = ["and", "or", "from", "as", "then", "where", "order", "group", "limit"]
    private static let close = Array("]; ".utf8)
    private static let cut = Array("…".utf8)
    private static let alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_"
    private static let letters = ByteSet(alphabet)
    private static let name = ByteSet(alphabet + "0123456789")
    private static let number = ByteSet(alphabet + "0123456789.")
    /// ASCII letters, digits and `_`. What is not ASCII is one too, where it is not a space (`Bytes.isIn`).
    private static let inValue = ByteSet(alphabet + "0123456789")
    private static let inWord = ByteSet(alphabet + "0123456789$@#")
    private static let backslash = ByteSet("\\")
    /// The letters of a space written out: `\n`.
    private static let written = ByteSet("nrt")
    /// The spaces there may be in a row.
    private static let most = 20
}

extension Bytes {
    /// Whether what is there is one of the set, or outside ASCII and not a space (`spaces`, in `contract/redact.json`).
    func isIn(_ set: ByteSet, at i: Int) -> Bool {
        guard let byte = self[i] else { return false }
        return byte < 0x80 ? set.has[Int(byte)] : Ascii.spaceSize(bytes, i) == 0
    }

    /// The same, for what ends there.
    func isIn(_ set: ByteSet, before i: Int) -> Bool {
        guard let byte = self[i - 1] else { return false }
        return byte < 0x80 ? set.has[Int(byte)] : ![2, 3].contains { i >= $0 && Ascii.spaceSize(bytes, i - $0) == $0 }
    }

    /// After the ones there.
    func skipWord(_ set: ByteSet, from: Int) -> Int {
        var at = from
        while isIn(set, at: at) { at += 1 }
        return at
    }

    /// Whether there is any from there on.
    func hasAny(_ set: ByteSet, from: Int) -> Bool {
        var at = from
        while at < count {
            if isIn(set, at: at) { return true }
            at += max(Ascii.spaceSize(bytes, at), 1)
        }
        return false
    }
}
