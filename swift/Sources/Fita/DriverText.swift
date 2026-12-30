import Foundation

/// What a driver writes in a text and never leaves the app (`contract/driver_text.json`): the password in a connection
/// address (`postgres://shop:test@db/shop`), and the values of the row that a database quotes in its error
/// (`Key (email)=(…) already exists.`). The app repeats that text in its own errors and logs, so it is looked for in
/// every text, and no option lets it through.
///
/// What says where it broke stays: the user and the host of the address, the constraint, the table and the columns.
///
/// The searches only go forward over the UTF-8 bytes, with no regular expression: the text comes from outside.
/// Everything they look for starts and ends in a whole character, so no cut falls in the middle of one.
struct DriverText {
    private var text: Bytes
    /// The bytes it has. What is hidden never makes a new sentence, and may leave the text much longer: what it has is
    /// asked to the text that came.
    private let has: [Bool]

    private init(_ text: Bytes) {
        self.text = text
        var has = [Bool](repeating: false, count: 256)
        for byte in text.bytes { has[Int(byte)] = true }
        self.has = has
    }

    /// The text without the passwords and the values a driver wrote in it, or `nil` when it has none.
    static func hide(_ text: String, _ known: Known = Known()) -> String? {
        // a text that is only a row goes first: a value in it could be taken for the start of a query
        if known.query, let row = QueryLog.hideRow(text) { return row }
        let came = Bytes(Array(text.utf8))
        let passwords = Addresses.passwords(came)
        let read = passwords.isEmpty ? came : came.hiding(passwords)
        let left = hideKnown(read, known) ?? (passwords.isEmpty ? nil : read)
        let hidden = left.map { String(decoding: $0.bytes, as: UTF8.self) }
        return known.query ? QueryLog.hideOpening(hidden ?? text) ?? hidden : hidden
    }

    /// The text without the password of each address, or `nil` when it has none.
    static func hidePasswords(_ text: String) -> String? {
        let bytes = Bytes(Array(text.utf8))
        let found = Addresses.passwords(bytes)
        return found.isEmpty ? nil : String(decoding: bytes.hiding(found).bytes, as: UTF8.self)
    }

    // MARK: - The readings

    /// What comes first is what the text is, and the rules read it in that order. But where a statement ends is not always
    /// certain: a value may have a quote nobody escaped, or a database's error in it, and a text may be many logs, one
    /// after the other. So each rule also reads, alone, the text as it came, and what any of the readings hides is hidden.
    private static func hideKnown(_ text: Bytes, _ known: Known) -> Bytes? {
        let inOrder = hideInOrder(text, known)
        let isChanged = inOrder.bytes != text.bytes
        // most texts have neither a value nor a statement, and are read once
        if !isChanged, StatementText.FirstWord.next(text, from: 0) == text.count { return nil }
        let out = Readings.hideAny(text) { it, isFirst in
            let mysql = known.mysql || MySQL.isIn(it)
            var sentences = DriverText(it)
            sentences.hideSentences()
            let leads = QueryLog.hide(it, isQuery: known.query, mysql: mysql, isGORM: known.gorm, onlyLeads: true)
            var readings = [
                Readings.One(of: it, left: isFirst ? inOrder : hideInOrder(it, known)),
                Readings.One(of: it, left: sentences.text),
                Readings.One(of: it, left: leads ?? it),
            ]
            readings += statementReadings(it, known, mysql, isJoined: isChanged)
            // a value in a sentence may have `params: [` in it, which takes what is after it, a query with values too
            if let told = Readings.blankHidden(it, sentences.text) {
                readings.append(Readings.One(of: told, left: hideInOrder(told, known)))
            }
            // in standard SQL a backslash escapes nothing: the quote after it closes the value
            if let standard = Readings.blankEscapes(it) {
                readings.append(Readings.One(of: standard, left: hideInOrder(standard, known)))
                readings += statementReadings(standard, known, mysql, isJoined: isChanged)
            }
            return readings
        }
        return out.bytes == text.bytes ? nil : out
    }

    /// The readings that look for a statement, but the one of all the rules in order.
    private static func statementReadings(_ text: Bytes, _ known: Known, _ mysql: Bool, isJoined: Bool) -> [Readings.One] {
        var statements = DriverText(text)
        statements.hideStatements(mysql)
        let each = QueryLog.eachStatement(text, mysql: mysql, isGORM: known.gorm, isJoined: isJoined)
        var readings = [
            Readings.One(of: text, left: statements.text),
            Readings.One(of: text, left: text.hiding(StatementText.beforeError(text, mysql: mysql, toLast: true))),
            Readings.One(of: text, left: text.hiding(each)),
        ]
        // as though the statements with more words before the table were not any: what follows them may be read otherwise
        if let plainer = StatementShape.blankWords(text) {
            readings.append(Readings.One(of: plainer, left: hideInOrder(plainer, known)))
        }
        return readings
    }

    private static func hideInOrder(_ text: Bytes, _ known: Known) -> Bytes {
        guard known.query else { return hideOnce(text, known) }
        // knowing the logger never hides less: its rules read what is left of the text after all the others
        return hideOnce(hideOnce(text, Known(mysql: known.mysql, gorm: known.gorm)), known)
    }

    private static func hideOnce(_ text: Bytes, _ known: Known) -> Bytes {
        var all = DriverText(text)
        let mysql = known.mysql || MySQL.isIn(text)
        // What comes first is what the text is: a query in the value of a sentence is not one, nor a sentence in the value of
        // a query. So a query after a sentence waits for the sentences before it.
        let sentences = Sentences()
        all.hideQueries(known, mysql, sentences)
        if sentences.rest > 0 {
            all.hideSentences(sentences.rest)
            all.hideQueries(known, mysql)
        }
        all.hideSentences()
        all.apply(PostgresLines.values(all.text))
        return all.text
    }

    private mutating func hideQueries(_ known: Known, _ mysql: Bool, _ sentences: Sentences? = nil) {
        // before anything reads the statement in it as one of a sentence
        apply(QueryFields.values(text, mysql: mysql, sentences))
        hideStatements(mysql, sentences)
        text = QueryLog.hide(text, isQuery: known.query, mysql: mysql, isGORM: known.gorm, sentences) ?? text
    }

    private mutating func hideStatements(_ mysql: Bool, _ sentences: Sentences? = nil) {
        for values in StatementText.kinds { apply(values(text, mysql, sentences)) }
    }

    /// The sentences with which a driver repeats a value: the ones that start before the last `rest` bytes.
    private mutating func hideSentences(_ rest: Int = 0) {
        apply(Considered.values(text, to: text.count - rest))
        apply(NotAddress.values(text, to: text.count - rest))
        for sentence in Sentence.all where sentence.needs.allSatisfy({ has[Int($0)] }) {
            apply(sentence.values(text, to: text.count - rest))
        }
    }

    /// Puts `[redacted]` in place of each range.
    private mutating func apply(_ ranges: [Range<Int>]) {
        if !ranges.isEmpty { text = text.hiding(ranges) }
    }
}

/// What else is known of a text besides what is written in it.
struct Known {
    /// The error is of MySQL or MariaDB, where what is between double quotes is a text.
    var mysql = false
    /// The logger is the one of an ORM's queries.
    var query = false
    /// What GORM gives a structured logger: the values it writes are between double quotes, where its names are not.
    var gorm = false
}

/// The first reading of the queries of a text stops, in each kind of them, at the first one with a sentence of a driver
/// before it: it may be in the value the sentence repeats.
final class Sentences {
    /// How much of the text is left to read, at most.
    fileprivate(set) var rest = 0
}

/// Whether a sentence of a driver starts between two places of a text, which only go forward.
struct AfterSentence {
    private static let starts = Set(Sentence.all.map(\.start) + Considered.names).map { $0 }

    private let text: Bytes
    private let sentences: Sentences?
    private var marks: [(mark: [UInt8], at: Int)]?
    /// The start of the line of Python's, whose value comes before it.
    private var line = 0
    private var next = -1

    init(_ text: Bytes, _ sentences: Sentences?) {
        self.text = text
        self.sentences = sentences
    }

    mutating func callAsFunction(_ from: Int, _ to: Int) -> Bool {
        guard let sentences, first(from) < to else { return false }
        sentences.rest = max(sentences.rest, text.count - to)
        return true
    }

    private mutating func first(_ from: Int) -> Int {
        if next >= from { return next }
        var marks = marks ?? starting()
        next = line < from ? text.count : line
        for i in marks.indices {
            if marks[i].at < from { marks[i].at = text.find(marks[i].mark, from: from) ?? text.count }
            next = min(next, marks[i].at)
        }
        self.marks = marks
        return next
    }

    private mutating func starting() -> [(mark: [UInt8], at: Int)] {
        line = NotAddress.line(text)
        return AfterSentence.starts.compactMap { mark in text.find(mark, from: 0).map { (mark, $0) } }
    }
}

/// Python's `'ana' does not appear to be an IPv4 or IPv6 interface`, where the value comes before the sentence.
private enum NotAddress {
    private static let mark = Array(" does not appear to be an IPv4 or IPv6 ".utf8)
    /// The sentence of another library, which has the value twice.
    private static let argument = Array("invalid input for query argument $".utf8)

    /// Where the line of the first one starts, or the end of the text.
    static func line(_ text: Bytes) -> Int {
        guard let at = text.find(mark, from: 0) else { return text.count }
        return text.last([Ascii.newline], from: 0, to: at).map { $0 + 1 } ?? 0
    }

    static func values(_ text: Bytes, to limit: Int) -> [Range<Int>] {
        var found: [Range<Int>] = []
        var from = 0
        while let at = text.find(mark, from: from) {
            let line = text.last([Ascii.newline], from: from, to: at).map { $0 + 1 } ?? from
            from = at + mark.count
            if text.find(argument, from: line, to: at) != nil { continue }
            var start = at
            while start > line, Ascii.isDigit(text.bytes[start - 1]) { start -= 1 }
            if start < at {
                found.append(start..<at)
            } else if let start = opening(text, line, at - 1, limit) {
                found.append(start..<(at - 1))
            }
        }
        return found
    }

    /// After the first quote of the line that opens a value: this one may have others inside.
    private static func opening(_ text: Bytes, _ line: Int, _ close: Int, _ limit: Int) -> Int? {
        guard close >= line, let quote = text[close], Ascii.isQuote(quote) else { return nil }
        var next = line
        while let at = text.find([quote], from: next, to: close) {
            next = at + 1
            if next > limit { return nil }
            let isBytes = text[at - 1].map { $0 | 0x20 == 0x62 } ?? false
            if text.startsWord(at) || (isBytes && text.startsWord(at - 1)) { return next < close ? next : nil }
        }
        return nil
    }
}

/// What says that a text is about MySQL or MariaDB.
private enum MySQL {
    static func isIn(_ text: Bytes) -> Bool {
        var at = text.first(of: initials, from: 0)
        while at < text.count {
            if isSaid(text, at) { return text.find(another, from: 0) == nil && !isOracle(text) }
            at = text.first(of: initials, from: at + 1)
        }
        return false
    }

    /// `ORA-00933`
    private static func isOracle(_ text: Bytes) -> Bool {
        var next = 0
        while let at = text.find(oracle, from: next) {
            next = at + 1
            if text.startsWord(at), let digit = text[at + oracle.count], Ascii.isDigit(digit) { return true }
        }
        return false
    }

    private static func isSaid(_ text: Bytes, _ at: Int) -> Bool {
        if anywhere.contains(where: { text.hasWord($0, at: at) }) { return true }
        guard text.startsWord(at) else { return false }
        if starts.contains(where: { text.hasWord($0, at: at) }) { return true }
        if text.hasWord(code, at: at) {
            let end = text.skip(letters, from: at + code.count)
            return 2...30 ~= end - at - code.count && text[end] == 0x5F
        }
        if text.hasWord(error, at: at) {
            var reader = Reader(text, at + error.count)
            return reader.take(.digits, 4...4) && reader.take(" (") && reader.take(word, 5...5) && reader.take(")")
        }
        guard text.hasWord(state, at: at) else { return false }
        var reader = Reader(text, at + state.count)
        if text.hasWord(table, at: reader.at) {
            reader.at += table.count
            return reader.take(.digits, 2...2) && reader.take("]")
        }
        guard reader.take(word, 5...5), reader.take("]: ") else { return false }
        let end = text.first(of: end, from: reader.at)
        guard 1...100 ~= text.characters(reader.at, end) else { return false }
        reader.at = end
        return reader.take(": ") && text[reader.at] != 0x30 && reader.take(.digits, 4...4) && reader.take(" ")
    }

    private static let initials = ByteSet("eEmMsSuUdD")
    private static let anywhere = ["error in your sql syntax", "mysql", "my_sql", "mariadb"].map { Array($0.utf8) }
    private static let starts = ["unknown column '", "duplicate entry '"].map { Array($0.utf8) }
    private static let code = Array("er_".utf8)
    private static let error = Array("error ".utf8)
    private static let state = Array("sqlstate[".utf8)
    private static let table = Array("42s".utf8)
    private static let another = Array("[Microsoft]".utf8)
    private static let oracle = Array("ORA-".utf8)
    private static let alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
    private static let letters = ByteSet(alphabet)
    private static let word = ByteSet(alphabet + "0123456789_")
    private static let end = ByteSet("\n:")
}

/// What MongoDB puts in `errInfo` when a document does not pass the collection's validation.
private enum Considered {
    static let names = ["failingDocumentId", "consideredValue"].map { Array($0.utf8) }

    static func values(_ text: Bytes, to limit: Int) -> [Range<Int>] {
        var found: [Range<Int>] = []
        var next = names.map { _ in Search() }
        var from = 0
        while true {
            let places = names.indices.map { i in next[i].next(from) { text.find(names[i], from: $0) ?? text.count } }
            guard let at = places.min(), at < text.count else { return found }
            from = at + 1
            var reader = Reader(text, at + (places[0] == at ? names[0] : names[1]).count)
            if places[0] != at { _ = reader.take("s") }
            let quote = text.skip(backslash, from: reader.at)
            if let byte = text[quote], Ascii.isQuote(byte) { reader.at = quote + 1 }
            _ = reader.spaces(0...20)
            guard reader.take("=>") || reader.take(":") || reader.take("=") else { continue }
            _ = reader.spaces(0...20)
            if reader.at > limit { return found }
            let end = ObjectText.endOfValue(text.bytes, reader.at)
            if end > reader.at {
                found.append(reader.at..<end)
                from = end
            }
        }
    }

    private static let backslash = ByteSet("\\")
}

/// Bytes to look for, any of them.
struct ByteSet: Sendable {
    let has: [Bool]

    init(_ bytes: String = "", notASCII: Bool = false, starting: [Int] = []) {
        var has = [Bool](repeating: false, count: 128) + [Bool](repeating: notASCII, count: 128)
        for byte in bytes.utf8 { has[Int(byte)] = true }
        for byte in starting { has[byte] = true }
        self.has = has
    }

    static let space = " \t\n\u{0B}\u{0C}\r"
    /// What a space of more than one byte starts with.
    static let wideSpace = [0xC2, 0xE1, 0xE2, 0xE3, 0xEF]
    static let digits = ByteSet("0123456789")
}

/// A text as UTF-8 bytes, and the searches in it.
struct Bytes {
    static let redacted = Array(Redact.redacted.utf8)

    let bytes: [UInt8]

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var count: Int { bytes.count }

    /// The byte at that place, or `nil` outside the text.
    subscript(_ i: Int) -> UInt8? { i >= 0 && i < bytes.count ? bytes[i] : nil }

    /// Where the mark is from there on, or `nil`. `memchr` reads many bytes at once.
    func find(_ mark: [UInt8], from: Int, to end: Int? = nil) -> Int? {
        let end = end ?? bytes.count
        guard let first = mark.first, from >= 0 else { return nil }
        return bytes.withUnsafeBytes { all in
            guard let base = all.baseAddress else { return nil }
            var at = from
            while at + mark.count <= end {
                guard let found = memchr(base + at, Int32(first), end - mark.count + 1 - at) else { return nil }
                at = UnsafeRawPointer(found) - base
                if mark.count == 1 || memcmp(base + at, mark, mark.count) == 0 { return at }
                at += 1
            }
            return nil
        }
    }

    func has(_ mark: [UInt8], at i: Int) -> Bool {
        guard i >= 0, i + mark.count <= bytes.count else { return false }
        return bytes.withUnsafeBytes { all in all.baseAddress.map { memcmp($0 + i, mark, mark.count) == 0 } ?? false }
    }

    func has(_ mark: [UInt8], before end: Int) -> Bool { has(mark, at: end - mark.count) }

    /// The first of the marks from there on, each one looked for only before the one already found.
    func first(of marks: [[UInt8]], from: Int) -> Int? {
        marks.reduce(nil) { found, mark in find(mark, from: from, to: found.map { min($0 + mark.count, count) }) ?? found }
    }

    /// The last of the mark before `end`, or `nil`.
    func last(_ mark: [UInt8], from: Int, to end: Int) -> Int? {
        guard let first = mark.first else { return nil }
        return bytes.withUnsafeBufferPointer { all in
            var at = end - mark.count
            while at >= from {
                if all[at] == first, has(mark, at: at) { return at }
                at -= 1
            }
            return nil
        }
    }

    /// The last of the mark in the line, for a value may have others in it. Without it, the value has a line break: the
    /// end of the text.
    func lastOfLine(_ mark: [UInt8], from: Int) -> Int {
        last(mark, from: from, to: first(of: Bytes.breaks, from: from) ?? count) ?? count
    }

    /// The first place from there on with one of these bytes, or the end of the text.
    func first(of set: ByteSet, from: Int, to end: Int? = nil) -> Int { skip(from, while: false, set, to: end) }

    /// The same, for a set of what is not a space: a space ends it too, in any script.
    func firstOrSpace(of set: ByteSet, from: Int) -> Int {
        var at = first(of: set, from: from)
        // what only has the first byte of a space is not one
        while let byte = self[at], byte >= 0x80, plainSpace(at) == 0 { at = first(of: set, from: at + 1) }
        return at
    }

    /// The first place from there on with none of these bytes, or the end of the text.
    func skip(_ set: ByteSet, from: Int) -> Int { skip(from, while: true, set) }

    func skip(_ set: ByteSet, or other: ByteSet, from: Int) -> Int {
        var at = from
        while at < count, set.has[Int(bytes[at])] || other.has[Int(bytes[at])] { at += 1 }
        return at
    }

    private func skip(_ from: Int, while inside: Bool, _ set: ByteSet, to end: Int? = nil) -> Int {
        let end = end ?? bytes.count
        var at = from
        while at < end, set.has[Int(bytes[at])] == inside { at += 1 }
        return min(at, end)
    }

    /// Whether what is between them is a name, and not the value of who mixed up the quotes.
    func isName(_ from: Int, _ to: Int) -> Bool {
        to > from && to - from <= Bytes.short && skip(Bytes.name, from: from) >= to
    }

    /// How long what may be a word or a name is, at most.
    static let short = 300
    static let name = ByteSet("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789.$ -")

    /// Up to nine digits, a colon and a space (`LINE 1: `): where they end, or `nil`.
    func afterNumber(at start: Int) -> Int? {
        var at = start
        while at - start < 9, let byte = self[at], Ascii.isDigit(byte) { at += 1 }
        return at > start && has(Bytes.colonSpace, at: at) ? at + 2 : nil
    }

    static let colonSpace = Array(": ".utf8)
    /// A line break, which a text written with `debugDescription` has as `\n`.
    static let breaks = ["\n", "\\n"].map { Array($0.utf8) }
}

// MARK: - The address

/// `scheme://user:password@host`: the password, which may have `/`, `:` and `@` in it when the app did not encode it.
private enum Addresses {
    private static let mark = Array("://".utf8)
    private static let at: [UInt8] = [0x40]

    static func passwords(_ text: Bytes) -> [Range<Int>] {
        var found: [Range<Int>] = []
        var next = 0
        // the end of the last address read, which is not looked for again
        var end = 0
        while let start = text.find(mark, from: next) {
            let user = start + mark.count
            next = user
            let colon = text.firstOrSpace(of: userEnd, from: user)
            // `[::1]` is a host, and what comes after a host is its port
            guard text[colon] == Ascii.colon, text[user] != Ascii.openBracket, !isPort(text, colon + 1) else { continue }
            let from = colon + 1
            if end < from { end = text.firstOrSpace(of: outside, from: from) }
            guard var last = text.find(at, from: from, to: end) else {
                if let to = withSpaces(text, from) {
                    found.append(from..<to)
                    next = to
                } else {
                    // no other address starts in this one with a password
                    next = end
                }
                continue
            }
            // up to the last `@` before the path
            while true {
                let more = text.firstOrSpace(of: hostEnd, from: last + 1)
                guard text[more] == at[0] else { break }
                last = more
            }
            next = last
            if last > from { found.append(from..<last) }
        }
        return found
    }

    /// Only digits, or nothing, up to what ends a host.
    private static func isPort(_ text: Bytes, _ start: Int) -> Bool {
        let end = text.skip(.digits, from: start)
        return text[end].map { portEnd.has[Int($0)] } ?? true || text.plainSpace(end) > 0
    }

    /// A password with a space in it, which only a wrong address has: up to the `@`, near and on the same line.
    private static func withSpaces(_ text: Bytes, _ from: Int) -> Int? {
        guard let end = text.find(at, from: from, to: min(from + 4 * near + 1, text.count)) else { return nil }
        guard text.first(of: notInSpaces, from: from) == end else { return nil }
        return String(decoding: text.bytes[from..<end], as: UTF8.self).count <= near ? end : nil
    }

    /// How far the `@` of a password with spaces is, in characters.
    private static let near = 100
    private static let notInSpaces = ByteSet("@\n\"'`<>")

    /// What ends an address in a text.
    private static let stops = ByteSet.space + "\"'`<>"
    private static let outside = ByteSet(stops, starting: ByteSet.wideSpace)
    private static let userEnd = ByteSet(stops + "/?#@:", starting: ByteSet.wideSpace)
    private static let hostEnd = ByteSet(stops + "/?#@", starting: ByteSet.wideSpace)
    private static let portEnd = ByteSet(stops + "/?#,;)]}")
}

// MARK: - The row

/// A sentence that quotes a value: what comes before it, what opens it and where it ends.
private struct Sentence: Sendable {
    enum End {
        /// The first of the marks. Without one, it is not a value.
        case upTo([String])
        /// The same, unless what is there is a word of SQL, or the name of a column.
        case unlessWord([String])
        case unlessName([String])
        case unlessLastName(String)
        /// The rest of the line, unless what is there, with no quotes around it, is a name and nothing else.
        case unlessNamed
        /// The first of the mark, or the end of the text.
        case first(String)
        /// The last of the mark in the line, or the end of the text.
        case last(String)
        /// The line break.
        case line
        case rest
        /// The ones of one sentence only.
        case key, row, near, entry, laravel, quoted, planner, knex, reason, format, executed, command
        /// The last of the mark in the line, where only a real line break ends one: the value is written with its own as `\n`.
        case lastWritten(String)
        /// The last of the mark in the text, or its end.
        case lastOfText(String)
    }

    let start: [UInt8]
    /// After `start` comes something and then this: `for type integer: "`. At most `within` characters further on.
    let then: [UInt8]?
    let within: Int
    /// The quote that opens the value, which may have backslashes before it.
    let quote: UInt8?
    let end: End
    /// The marks of `end`.
    let marks: [[UInt8]]
    /// The bytes every text with it has: looking for each start costs more.
    let needs: [UInt8]

    init(
        _ start: String, then: String? = nil, within: Int = 300, quote: Character? = nil, _ end: End, sign: String = ""
    ) {
        self.start = Array(start.utf8)
        self.then = then.map { Array($0.utf8) }
        self.within = within
        needs = Array(Set((start + (then ?? "") + (quote.map(String.init) ?? "") + sign).utf8))
        self.quote = quote?.asciiValue
        self.end = end
        switch end {
        case .upTo(let marks), .unlessWord(let marks), .unlessName(let marks): self.marks = marks.map { Array($0.utf8) }
        case .last(let mark), .first(let mark), .unlessLastName(let mark), .lastOfText(let mark), .lastWritten(let mark):
            marks = [Array(mark.utf8)]
        case .key: marks = [") already exists", ") is not present in", ") is still referenced", ") conflicts with"].map { Array($0.utf8) }
        case .entry: marks = [Array("' for key".utf8)]
        case .laravel: marks = [[Ascii.closeParen]]
        case .planner: marks = ["\nSort: ", "\\nSort: ", " planner returned error"].map { Array($0.utf8) }
        case .knex: marks = [Array("__knexQueryUid".utf8)]
        case .command: marks = [Array("], CommandType='".utf8)]
        case .executed: marks = [Array("` with arguments [".utf8)]
        case .format: marks = [" into binary format for ", " into text format for "].map { Array($0.utf8) }
        case .reason: marks = [" does not appear to be an IPv4 or IPv6 ", " ("].map { Array($0.utf8) }
        case .line, .rest, .row, .near, .quoted, .unlessNamed: marks = []
        }
    }

    /// `column "…" does not exist`: a name stays, and the value of who mixed up the quotes does not.
    private static func missing(_ what: String) -> Sentence {
        Sentence("\(what) ", quote: "\"", .unlessName(["\" does not exist", "\\\" does not exist"]))
    }

    /// The value goes from the quote after `start` to the last one of the line.
    private static func quoted(_ start: String, _ quote: Character, then: String? = nil) -> Sentence {
        Sentence(start, then: then, quote: quote, .last(String(quote)))
    }

    static let all: [Sentence] = [
        // Postgres, in any language of the server: `Key (email)=(ana@example.com) already exists.`
        Sentence(")=(", .key),
        Sentence("Failing row contains (", .row),
        Sentence("invalid input syntax for ", then: ": ", quote: "\"", .last("\"")),
        Sentence("invalid input value for ", then: ": ", quote: "\"", .last("\"")),
        Sentence("malformed array literal: ", quote: "\"", .last("\"")),
        Sentence("malformed record literal: ", quote: "\"", .last("\"")),
        Sentence("field value out of range: ", quote: "\"", .last("\"")),
        Sentence("value ", quote: "\"", .upTo(["\" is out of range", "\\\" is out of range"])),
        Sentence(" at or near ", quote: "\"", .near),
        missing("column"),
        // SQLite
        Sentence("near ", quote: "\"", .unlessWord(["\": syntax error", "\\\": syntax error"])),
        Sentence("unrecognized token: ", quote: "\"", .last("\"")),
        // MySQL and MariaDB
        Sentence("Duplicate entry ", quote: "'", .entry),
        Sentence("Truncated incorrect ", then: " value: ", quote: "'", .last("'")),
        Sentence(" value: ", quote: "'", .upTo(["' for column", "' for function"])),
        Sentence(" near ", quote: "'", .upTo(["' at line "])),
        // SQL Server
        Sentence("The duplicate key value is (", .first(").")),
        Sentence("varchar value ", quote: "'", .upTo(["' to data type"])),
        Sentence("Truncated value: ", quote: "'", .last("'")),
        // Oracle
        Sentence("row with column values (", .last(")")),
        // MongoDB
        Sentence("dup key: {", .last("}")),
        // what a library adds: the parameters
        Sentence("\nparams: ", .rest),
        Sentence("\\nparams: ", .rest),
        Sentence("[parameters: ", .lastWritten("]")),
        // Go, about an address it could not read
        Sentence("invalid port ", quote: "\"", .upTo(["\" after host", "\\\" after host"])),
        Sentence("invalid URL escape ", quote: "\"", .last("\"")),
        // Postgres, a value that does not fit its format
        Sentence("invalid value ", quote: "\"", .upTo(["\" for \"", "\\\" for \\\""])),
        // Java's Postgres driver: a value of the wrong type, and the statement with a quote that never closes
        Sentence("Bad value for type ", then: " : ", .line),
        Sentence("Bad value for type timestamp/date/time: ", .line),
        Sentence(" started at position ", then: " in SQL ", .first(". Expected ")),
        // Laravel writes the values in the statement with no quotes: the whole of it goes
        Sentence(" (Connection: ", then: ", SQL: ", .laravel),
        Sentence(" (SQL: ", .laravel),
        // more of Postgres
        missing("role"),
        missing("database"),
        missing("relation"),
        quoted("invalid value for parameter ", "\"", then: ": "),
        quoted(" in tsquery: ", "\""),
        Sentence("time zone ", quote: "\"", .upTo(["\" not recognized", "\\\" not recognized"])),
        // more of SQLite
        Sentence("no such column: ", quote: "\"", .unlessName(["\" - should this be", "\\\" - should this be"])),
        Sentence("no such column: ", .unlessNamed),
        quoted("bad JSON path: ", "'"),
        // more of MySQL
        quoted("XPATH syntax error: ", "'"),
        quoted(" can't be set to the value of ", "'"),
        Sentence("Unknown column ", quote: "'", .unlessName(["' in '"])),
        Sentence("Unknown database ", quote: "'", .unlessLastName("'")),
        // more of MongoDB
        Sentence("Failed to parse ", then: " ", quote: "'", .upTo(["' in $convert"])),
        Sentence("Error parsing date string ", quote: "'", .upTo(["'; "])),
        quoted("unrecognized time zone identifier: ", "\""),
        Sentence(" with non-numeric argument: {", .last("}")),
        Sentence(" of non-numeric type. {", .upTo(["} has the field "])),
        Sentence("Cannot create field ", then: " in element {", .last("}")),
        Sentence("unknown operator: ", .unlessNamed),
        Sentence("Unknown expression ", .unlessNamed, sign: "$"),
        quoted("no such command: ", "'"),
        // Redis, and its client for Python
        Sentence("unknown command ", quote: "'", .upTo(["', with args beginning"])),
        Sentence("unknown command ", quote: "`", .upTo(["`, with args beginning"])),
        quoted("with args beginning with: ", "'"),
        quoted("with args beginning with: ", "`"),
        Sentence("unknown subcommand ", quote: "'", .upTo(["'. Try "])),
        quoted(" for CONFIG SET - ", "'"),
        Sentence("Error in ACL SETUSER modifier ", quote: "'", .upTo(["': "])),
        quoted("user_script:", "'", then: " near "),
        Sentence("Command # ", then: " (", .upTo([") of pipeline caused error"])),
        // a number that does not fit, with the expression around it, in MySQL
        quoted(" value is out of range in ", "'"),
        // what Postgres says of a JSON, without the label of its line
        Sentence("Token ", quote: "\"", .upTo(["\" is invalid", "\\\" is invalid"])),
        quoted("Expected end of input, but found ", "\""),
        quoted("Expected array element or \"]\", but found ", "\""),
        quoted("Expected \",\" or \"]\", but found ", "\""),
        quoted("Expected \":\", but found ", "\""),
        quoted("Expected JSON value, but found ", "\""),
        quoted("Expected string, but found ", "\""),
        quoted("Expected string or \"}\", but found ", "\""),
        quoted("Expected \",\" or \"}\", but found ", "\""),
        Sentence("JSON data, line ", then: ": ", .line),
        // asyncpg, which cuts the value: `$1: 'ana' ('str' object cannot be interpreted as an integer)`
        Sentence("invalid input for query argument $", then: ": ", .reason),
        // pgx, which writes any value of Go there
        Sentence("unable to encode ", .format),
        quoted("invalid UUID ", "'"),
        quoted("invalid UUID ", "\""),
        // a piece of the statement, in a database that says nothing after it
        Sentence("near ", quote: "\"", .quoted),
        // MongoDB, the query it could not run
        Sentence("error processing query: ", then: "Tree: ", within: 2000, .planner),
        // Hibernate's parameters, and what it read
        Sentence("binding parameter ", then: "- [", .lastOfText("]")),
        Sentence("extracted value ", then: "-> [", .lastOfText("]")),
        Sentence("extracted value ", then: "- [", .lastOfText("]")),
        // EF Core's
        Sentence("[Parameters=[", .command),
        // TypeORM's and Drizzle's, when the query is in a text of its own
        Sentence("-- PARAMETERS: [", .last("]")),
        Sentence("-- params: [", .last("]")),
        // knex's
        Sentence("bindings: [", .knex),
        Sentence("bindings\":[", .knex),
        Sentence("bindings\\\":[", .knex),
        // Prisma, which writes lines of the app's code before the object of the call: up to the blank line
        Sentence("` invocation", then: "{\n", within: 2000, .first("\n\n")),
        Sentence("` invocation", then: "{\\n", within: 2000, .first("\\n\\n")),
        // beyond the contract: a row GRDB did not find or could not read, and its query with the arguments
        Sentence("Key not found in table ", then: ": [", .lastOfText("]")),
        Sentence("could not decode ", then: "row: [", within: 2000, .lastOfText("]")),
        Sentence(ErrorReport.query, .executed),
    ]

    func values(_ text: Bytes, to limit: Int) -> [Range<Int>] {
        var found: [Range<Int>] = []
        var next = 0
        var columns = Columns()
        var ahead = Ahead()
        while let at = text.find(start, from: next, to: min(limit + start.count - 1, text.count)) {
            next = at + start.count
            if case .key = end, !columns.end(text, at) { continue }
            guard let from = opening(text, next), let to = ending(text, from, &ahead), to > from else { continue }
            found.append(from..<to)
            next = to
        }
        return found
    }

    /// What was already looked for further on. Without this, a text with the same beginning thousands of times would be
    /// read to the end each time.
    private struct Ahead {
        /// The text has none of the marks from there on.
        var closed = false
        var quote = Search()
        var apostrophe = Search()
        var bracket = Search()
        var line = Search()
        var mark = Search()
    }

    /// Where the value starts.
    private func opening(_ text: Bytes, _ start: Int) -> Int? {
        var at = start
        if let then {
            guard let found = text.find(then, from: at, to: min(at + within, text.count)) else { return nil }
            at = found + then.count
        }
        guard let quote else { return at }
        while text[at] == Ascii.backslash { at += 1 }
        return text[at] == quote ? at + 1 : nil
    }

    /// Where the value ends, or `nil` when it is not one.
    private func ending(_ text: Bytes, _ from: Int, _ ahead: inout Ahead) -> Int? {
        switch end {
        case .upTo: return firstMark(text, from, &ahead.closed)
        case .unlessWord: return firstMark(text, from, &ahead.closed).flatMap { Sentence.isWord(text, from, $0) ? nil : $0 }
        case .unlessName: return firstMark(text, from, &ahead.closed).flatMap { text.isName(from, $0) ? nil : $0 }
        case .last: return text.lastOfLine(marks[0], from: from)
        case .unlessLastName:
            let to = text.lastOfLine(marks[0], from: from)
            return text.isName(from, to) ? nil : to
        case .unlessNamed: return isNamed(text, from) ? nil : lineEnd(text, from)
        case .line: return lineEnd(text, from)
        case .rest: return text.count
        case .key: return firstMark(text, from, &ahead.closed) ?? text.lastOfLine([Ascii.closeParen], from: from)
        case .row: return Sentence.rowEnd(text, from)
        case .near:
            let to = Sentence.nearEnd(text, from + 1)
            return Sentence.isWord(text, from, to) ? nil : to
        case .entry:
            // the end of the sentence may be in the value: it is the last one of the line
            let last = text.lastOfLine(marks[0], from: from)
            return last < text.count ? last : text.find(marks[0], from: from) ?? last
        case .first: return text.find(marks[0], from: from) ?? text.count
        case .laravel, .lastOfText: return text.last(marks[0], from: from, to: text.count) ?? text.count
        case .quoted:
            let to = ahead.quote.next(from) { Sentence.nearEnd(text, $0) }
            return ahead.apostrophe.next(from) { text.find([Ascii.apostrophe], from: $0) ?? text.count } < to ? to : nil
        case .planner: return marks.reduce(text.count) { text.find($1, from: from, to: min($0 + $1.count, text.count)) ?? $0 }
        // the last ` (` says what is wrong with the value, and may repeat it
        case .reason, .lastWritten: return lastWritten(text, from, marks)
        // the last one of the line, because a value may have it, or the first one further on. With none the text was cut, unless
        // EF Core hid the values itself: `@p='?'`
        case .command:
            guard let next = firstMark(text, from, &ahead.closed) else { return Sentence.hasNoValues(text, from) ? nil : text.count }
            let line = ahead.line.next(from) { text.find([Ascii.newline], from: $0) ?? text.count }
            return max(next, text.last(marks[0], from: from, to: line) ?? next)
        // the arguments may be anywhere after it
        case .executed: return firstMark(text, from, &ahead.closed) == nil ? nil : text.count
        // the last format of the line: the value may have one
        case .format:
            let line = ahead.line.next(from) { text.find([Ascii.newline], from: $0) ?? text.count }
            guard ahead.mark.next(from, { text.first(of: marks, from: $0) ?? text.count }) < line else { return nil }
            return marks.compactMap { text.last($0, from: from, to: line) }.max()
        // the bracket right before what only knex writes next
        case .knex:
            guard let uid = firstMark(text, from, &ahead.closed) else { return nil }
            // with none between the two, looking back for each one would read the text again
            guard ahead.bracket.next(from, { text.find([Ascii.closeBracket], from: $0) ?? text.count }) < uid else { return nil }
            return text.last([Ascii.closeBracket], from: from, to: uid)
        }
    }

    /// `@p='?' (Size = 22), @q='?']`
    private static func hasNoValues(_ text: Bytes, _ from: Int) -> Bool {
        var reader = Reader(text, from)
        repeat {
            _ = reader.take("@")
            guard reader.take(parameter, 1...100), reader.take("='?'") else { return false }
            while reader.take(" (") {
                let end = text.first(of: parentheses, from: reader.at)
                guard text[end] == Ascii.closeParen, text.characters(reader.at, end) <= 100 else { return false }
                reader.at = end + 1
            }
        } while reader.take(", ")
        return reader.take("]")
    }

    private static let parameter = ByteSet(alphabet + "0123456789")
    private static let parentheses = ByteSet("()")

    private func firstMark(_ text: Bytes, _ from: Int, _ closed: inout Bool) -> Int? {
        if closed { return nil }
        let found = text.first(of: marks, from: from)
        closed = found == nil
        return found
    }

    /// The first of the marks that the line has, the last time it is there.
    private func lastWritten(_ text: Bytes, _ from: Int, _ marks: [[UInt8]]) -> Int {
        let end = text.find([Ascii.newline], from: from) ?? text.count
        return marks.lazy.compactMap { text.last($0, from: from, to: end) }.first ?? text.count
    }

    private func lineEnd(_ text: Bytes, _ from: Int) -> Int { text.first(of: Bytes.breaks, from: from) ?? text.count }

    /// Whether what is there is only a name, up to the end of the line or to a sign that closes it, or is in quotes.
    private func isNamed(_ text: Bytes, _ from: Int) -> Bool {
        guard let first = text[from] else { return true }
        if Ascii.isQuote(first) || first == Ascii.backslash { return true }
        let end = text.skip(Bytes.name, from: from)
        guard let byte = text[end], !Bytes.breaks.contains(where: { text.has($0, at: end) }) else { return true }
        let size = text.has(Sentence.cut, at: end) ? Sentence.cut.count : Sentence.afterName.has[Int(byte)] ? 1 : 0
        return size > 0 && !text.isIn(Sentence.inValue, at: end + size)
    }

    private static let cut = Array("…".utf8)
    private static let afterName = ByteSet("\"'\\)]},;:")
    private static let inValue = ByteSet(alphabet + "0123456789")

    /// The parenthesis, with a period or not, that ends the text, the line or what is between quotes.
    private static func rowEnd(_ text: Bytes, _ from: Int) -> Int {
        var next = from
        while let at = text.find([Ascii.closeParen], from: next) {
            let after = text[at + 1] == Ascii.dot ? at + 2 : at + 1
            guard let byte = text[after] else { return at }
            if afterRow.has[Int(byte)] { return at }
            next = at + 1
        }
        return text.count
    }

    /// The quote that closes a piece of the query: the value can have quotes of its own.
    private static func nearEnd(_ text: Bytes, _ from: Int) -> Int {
        var next = from
        while let at = text.find([Ascii.quote], from: next) {
            guard let byte = text[at + 1] else { return at }
            // the spaces of the contract: with another end, what comes after the value would go out
            if afterNear.has[Int(byte)] || Ascii.spaceSize(text.bytes, at + 1) > 0 { return at }
            next = at + 1
        }
        return text.count
    }

    private static let afterRow = ByteSet("\n\"'\\]")
    private static let afterNear = ByteSet(ByteSet.space + "\\),.:;']}")

    /// A word of SQL, or only signs: what is near a syntax error and is not a value.
    private static func isWord(_ text: Bytes, _ from: Int, _ to: Int) -> Bool {
        guard to > from, to - from <= Bytes.short else { return false }
        return text.skip(letters, from: from) >= to || text.first(of: notSigns, from: from) >= to
    }

    private static let alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_"
    private static let letters = ByteSet(alphabet)
    private static let notSigns = ByteSet(alphabet + "0123456789'\"")
}

/// Whether a list of columns ends where a `)=(` is: on the same line and with a space before it, for a formula,
/// `f(x)=(a+b)`, has none. It reads what is between two of them once.
private struct Columns {
    private var open: Int?
    private var read = 0

    /// How far they go, in bytes: 1000 characters, with room for the accents.
    private static let most = 1200

    mutating func end(_ text: Bytes, _ close: Int) -> Bool {
        text.bytes.withUnsafeBufferPointer { all in
            var at = close - 1
            while at >= read {
                if all[at] == Ascii.newline {
                    open = nil
                    break
                }
                if all[at] == Ascii.openParen, at > 0, all[at - 1] == Ascii.space {
                    open = at
                    break
                }
                at -= 1
            }
        }
        read = close
        return open.map { close - $0 < Columns.most } ?? false
    }
}

/// The line breaks of a text, in order. A kind the text does not have any more is not looked for again.
struct Breaks {
    private var next = Bytes.breaks.map { _ in -1 }

    /// Where the first one from there on starts and ends.
    mutating func from(_ from: Int, _ text: Bytes) -> Range<Int>? {
        var first: Range<Int>?
        for (kind, mark) in Bytes.breaks.enumerated() {
            if next[kind] < from { next[kind] = text.find(mark, from: from) ?? Int.max }
            if next[kind] < first?.lowerBound ?? Int.max { first = next[kind]..<(next[kind] + mark.count) }
        }
        return first
    }
}

/// The lines Postgres writes after the message, with the two spaces only it writes, in the languages of the server
/// Fita's customers use.
private enum PostgresLines {
    private static let labels = [
        "DETAIL", "DETALHE", "DETALLE", "CONTEXT", "CONTEXTO", "QUERY", "CONSULTA", "STATEMENT", "COMANDO", "SENTENCIA",
    ].map { Array("\($0):  ".utf8) }
    private static let numbered = ["LINE ", "LINHA ", "LINEA ", "LÍNEA "].map { Array($0.utf8) }
    private static let hidden = [")=(", "contains ("].map { Array($0.utf8) + Bytes.redacted }
    /// How far the columns of a sentence already hidden go.
    private static let columns = 2000
    private static let cause = Array("Caused by: ".utf8)
    private static let indent = ByteSet(" \t")
    private static let stack = ["at ", "... "].map { Array($0.utf8) }

    static func values(_ text: Bytes) -> [Range<Int>] {
        var found: [Range<Int>] = []
        var next = 0
        var breaks = Breaks()
        while let line = breaks.from(next, text) {
            next = line.upperBound
            // the sentence stays when its value is already gone: it says the constraint's columns
            guard let from = start(text, next), !isHidden(text, from) else { continue }
            let end = end(text, from, &breaks)
            found.append(from..<end)
            next = end
        }
        return found
    }

    /// Where the value of the line that starts there is.
    private static func start(_ text: Bytes, _ line: Int) -> Int? {
        guard let first = text[line], Ascii.isCapital(first) else { return nil }
        if let label = labels.first(where: { text.has($0, at: line) }) { return line + label.count }
        guard let label = numbered.first(where: { text.has($0, at: line) }) else { return nil }
        let number = line + label.count
        // the number may have gone with the statement before it
        let hidden = number + Bytes.redacted.count
        if text.has(Bytes.redacted, at: number), text.has(Bytes.colonSpace, at: hidden) { return hidden + 2 }
        return text.afterNumber(at: number)
    }

    private static func isHidden(_ text: Bytes, _ from: Int) -> Bool {
        if text.has(Bytes.redacted, at: from) { return true }
        let near = min(from + columns, text.count)
        guard text.find(Bytes.redacted, from: from, to: near) != nil else { return false }
        let end = Bytes.breaks.reduce(near) { text.find($1, from: from, to: $0) ?? $0 }
        return hidden.contains { text.find($0, from: from, to: end) != nil }
    }

    private static func end(_ text: Bytes, _ from: Int, _ breaks: inout Breaks) -> Int {
        var next = from
        while let line = breaks.from(next, text) {
            if startsAnother(text, line.upperBound) { return line.lowerBound }
            next = line.upperBound
        }
        return text.count
    }

    /// Whether what comes there is another of its lines, a library's, or the stack.
    private static func startsAnother(_ text: Bytes, _ line: Int) -> Bool {
        guard let first = text[line] else { return false }
        if first == Ascii.openBracket || first == Ascii.openParen || text.has(cause, at: line) { return true }
        let indented = text.skip(indent, from: line)
        if indented > line { return stack.contains { text.has($0, at: indented) } }
        // `HINT: `, `POSIÇÃO: `
        var at = line
        var letters = 0
        while letters < 12, let size = capital(text, at) {
            at += size
            letters += 1
        }
        guard letters >= 4 else { return false }
        return text.has(Bytes.colonSpace, at: at) || (text[at] == Ascii.space && text.afterNumber(at: at + 1) != nil)
    }

    /// The size in bytes of the capital letter there: one of ASCII, or Ç, Ã, É and Í.
    private static func capital(_ text: Bytes, _ at: Int) -> Int? {
        guard let byte = text[at] else { return nil }
        if Ascii.isCapital(byte) { return 1 }
        guard byte == 0xC3, let next = text[at + 1] else { return nil }
        return next == 0x87 || next == 0x83 || next == 0x89 || next == 0x8D ? 2 : nil
    }
}
