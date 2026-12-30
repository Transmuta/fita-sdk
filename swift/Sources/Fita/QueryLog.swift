import Foundation

/// The queries an ORM logs, without the values in them (`query_logs`, in `contract/driver_text.json`): the query stays,
/// and its parameters, written after it, go, with the values the app wrote by hand.
///
/// What says that a text is one of them is its shape: what the ORM writes before the query, or a whole statement at the
/// beginning of the text or of a line. `User Load balancer (2ms)` and `args=(1, 2)` are the app's own words.
struct QueryLog {
    /// Without its colours.
    private let text: Bytes
    /// Whether the logger's name says that it is one.
    private let isQuery: Bool
    private let isGORM: Bool
    private var values: StatementText.Values
    private var leads: Leads
    private var ahead = Ahead()
    private var isAfterSentence: AfterSentence

    /// The text without the values of the query, or `nil` when it is not one. With `onlyLeads`, a statement with nothing
    /// before it that says that it is one is not read.
    static func hide(
        _ text: Bytes, isQuery: Bool, mysql: Bool, isGORM: Bool = false, _ sentences: Sentences? = nil, onlyLeads: Bool = false
    ) -> Bytes? {
        guard isQuery || mayBeOne(text) else { return nil }
        let plain = Colors.strip(text)
        let read = plain ?? text
        var log = QueryLog(
            text: read, isQuery: isQuery, isGORM: isGORM, values: StatementText.Values(read, mysql: mysql),
            leads: Leads(read, isQuery: isQuery), isAfterSentence: AfterSentence(read, sentences))
        let found = log.read(onlyLeads: onlyLeads)
        guard found || (isQuery && !log.values.found.isEmpty) else { return nil }
        return log.values.found.isEmpty ? plain : read.hiding(log.values.found)
    }

    /// The values of every whole statement of the text, and not only of the first one: errors come one inside another, and
    /// a log may have many. Each ends where the driver says something, at the start of a log, or at the quote it is
    /// between. `isJoined` says that the text has something of a database's already: only then does a ` - ` or a `; `
    /// start another one, as in an app's own `job 7 - insert …` it does not.
    static func eachStatement(_ text: Bytes, mysql: Bool, isGORM: Bool, isJoined: Bool) -> [Range<Int>] {
        guard mayBeOne(text) else { return [] }
        var log = QueryLog(
            text: text, isQuery: false, isGORM: isGORM, values: StatementText.Values(text, mysql: mysql),
            leads: Leads(text, isQuery: false), isAfterSentence: AfterSentence(text, nil))
        var at = log.wholeStatement(from: 0, isJoined: isJoined)
        while at < text.count { at = log.wholeStatement(from: max(log.hideOne(at), at + 1), isJoined: isJoined) }
        return log.values.found
    }

    /// Hides the values of the statement there, and says where it ends.
    private mutating func hideOne(_ start: Int) -> Int {
        let how = StatementText.Values.How(isLog: true, hasTexts: isGORM, start: start)
        let quote = closingQuote(start)
        var end = start
        while true {
            let to = min(quote, leads.next(end)?.start ?? text.count, callerStart(end), saidStart(end))
            if to < end { return to }
            end = values.read(from: end, to: to, .text, how)
            if end <= to { return to }
        }
    }

    /// Where the quote right before a statement closes, before its backslashes, or the end of the text.
    private func closingQuote(_ start: Int) -> Int {
        guard let quote = text[start - 1], QueryLog.quotes.has[Int(quote)] else { return text.count }
        var first = start - 1
        while start - first < QueryLog.longestQuote, text[first - 1] == Ascii.backslash { first -= 1 }
        return ObjectText.closingQuote(text.bytes, first, start - 1).map { $0 - (start - first) } ?? text.count
    }

    /// The text of an ORM's logger without its values, when it is only a row, or an older SQLAlchemy's parameters:
    /// `('ana', 41)`. `nil` when it is not.
    static func hideRow(_ text: String) -> String? {
        hideRow(text) { log, row in log.isWholeRow(row) && (log.leads.next(0)?.start ?? log.text.count) > row }
    }

    /// The text of an ORM's logger, already read, without what the bracket it opens with has: what may be a row, and may
    /// be the app's words before a whole statement (`[db] select …`). `nil` when an ORM's words are in it, as in
    /// `[1] Query: select …`, or it opens with none.
    static func hideOpening(_ text: String) -> String? { hideRow(text) { log, _ in log.leads.next(0) == nil } }

    private static func hideRow(_ text: String, _ isOne: (inout QueryLog, Int) -> Bool) -> String? {
        let bytes = Bytes(Array(text.utf8))
        let read = Colors.strip(bytes) ?? bytes
        var log = QueryLog(
            text: read, isQuery: true, isGORM: false, values: StatementText.Values(read, mysql: false),
            leads: Leads(read, isQuery: true), isAfterSentence: AfterSentence(read, nil))
        guard let row = log.row(), isOne(&log, row) else { return nil }
        log.values.cover(row + 1, log.rowCloser(row) ?? read.count)
        return String(decoding: read.hiding(log.values.found).bytes, as: UTF8.self)
    }

    /// Whether the text is one that is worth reading: it has the word of a statement, or of what an ORM writes around one.
    private static func mayBeOne(_ text: Bytes) -> Bool {
        var at = text.first(of: initials, from: 0)
        while at < text.count {
            switch text.bytes[at] {
            case Ascii.closeBracket:
                if text[at + 1] == Ascii.space, closer(text[at + 2]) != nil { return true }
            case Ascii.openBracket:
                if text.hasWord(rows, at: at) { return true }
            case Ascii.closeParen:
                if text.hasWord(milliseconds, at: at - 2), let digit = text[at - 3], Ascii.isDigit(digit) { return true }
                // `(0.001) `
                if text[at + 1] == Ascii.space, text[at - 4] == Ascii.dot,
                    (1...3).allSatisfy({ text[at - $0].map(Ascii.isDigit) ?? false })
                {
                    return true
                }
            default:
                if words.contains(where: { text.hasWord($0, at: at) }) { return true }
                if spacedWords.contains(where: { text.hasWord($0, at: at) && text.plainSpace(at + $0.count) > 0 }) { return true }
            }
            at = text.first(of: initials, from: at + 1)
        }
        return false
    }

    private static let words = [
        "select", "insert", "update", "delete", "replace", "merge", "cast(", "execut", "args=", "query", "hibernate",
        "syntax error",
    ].map { Array($0.utf8) }
    private static let spacedWords = ["with", "call", "do", "create", "alter"].map { Array($0.utf8) }
    private static let rows = Array("[rows:".utf8)
    private static let milliseconds = Array("ms)".utf8)
    private static let initials = ByteSet("siudrmceaqhwSIUDRMCEAQHW][)")

    // MARK: - Where the query is

    /// What says where the query's parameters start.
    private enum Parameters {
        case none, sequelize, django
    }

    /// What was already looked for further on.
    private struct Ahead {
        var caller = Search()
        var breaks = Breaks()
        var sequelize = Search()
        var django = Search()
        var dash = Search()
        var said = Search()
    }

    /// Hides the query that starts at `start`, up to where it was called from, and the parameters after it. What looks
    /// like any of them inside a value is not one. `isBare` is when nothing before the query says that it is one: what
    /// comes after it may be what the driver says. `isFirst` is when it is before any lead: it ends at the next one. Says
    /// where it stopped.
    private mutating func hideQuery(
        _ start: Int, _ parameters: Parameters = .none, isBare: Bool = false, isFirst: Bool = false, hasTexts: Bool = false
    ) -> Int {
        let how = StatementText.Values.How(isLog: true, hasTexts: hasTexts || isGORM, start: start)
        var at = start
        while true {
            let opening = parametersStart(at, parameters)
            var to = min(callerStart(at), opening)
            if isBare { to = min(to, saidStart(at)) }
            if isFirst, let lead = leads.next(at), lead.start > 0 { to = min(to, lead.start) }
            at = values.read(from: at, to: to, .text, how)
            if at > to { continue }
            if parameters == .none || to == text.count || to != opening { return to }
            guard parameters == .django else {
                values.cover(opening + 2, text.count)
                return text.count
            }
            let open = opening + QueryLog.args.count
            let end = lineEnd(open)
            values.cover(open + 1, lastCloser(open, aliasStart(open, end) ?? end))
            return end
        }
    }

    private mutating func parametersStart(_ at: Int, _ kind: Parameters) -> Int {
        switch kind {
        case .none: return text.count
        case .sequelize:
            var next = ahead.sequelize
            defer { ahead.sequelize = next }
            return next.next(at) { parameters($0, kind) }
        case .django:
            var next = ahead.django
            defer { ahead.django = next }
            return next.next(at) { parameters($0, kind) }
        }
    }

    private mutating func callerStart(_ at: Int) -> Int {
        var (next, breaks) = (ahead.caller, ahead.breaks)
        defer { (ahead.caller, ahead.breaks) = (next, breaks) }
        return next.next(at) { StatementText.caller(text, from: $0, &breaks) }
    }

    private mutating func saidStart(_ at: Int) -> Int {
        var (dash, said) = (ahead.dash, ahead.said)
        defer { (ahead.dash, ahead.said) = (dash, said) }
        return min(
            dash.next(at) { StatementText.saidByDash(text, from: $0) }, said.next(at) { StatementText.said(text, from: $0) })
    }

    /// The database's name, which ends the line in the newer ones, and may be written in a value of the older ones.
    private func aliasStart(_ from: Int, _ end: Int) -> Int? {
        guard let start = text.last(QueryLog.alias, from: from, to: end) else { return nil }
        let name = start + QueryLog.alias.count
        let last = text.firstOrSpace(of: QueryLog.notInAlias, from: name)
        return last > name && Reader(text, last).afterSpaces.at >= end ? start : nil
    }

    /// Where the parameters are from there on: `; "ana", 41` or `; args=(`.
    private func parameters(_ from: Int, _ kind: Parameters) -> Int {
        var next = from
        while let at = text.find(kind == .django ? QueryLog.args : QueryLog.separator, from: next) {
            if kind == .django {
                if QueryLog.closer(text[at + QueryLog.args.count]) != nil { return at }
            } else if let first = text[at + 2] {
                let isEscaped = first == Ascii.backslash && text[text.skip(QueryLog.backslash, from: at + 2)] == Ascii.quote
                if isEscaped || QueryLog.opensValue.has[Int(first)] || Reader(text, at + 2).isWord(["null", "true", "false"]) { return at }
            }
            next = at + 1
        }
        return text.count
    }

    /// What comes first is what the text is: a lead further on may be in a value, which anybody writes.
    private mutating func read(onlyLeads: Bool) -> Bool {
        let first = leads.next(0)?.start ?? text.count
        var found = false
        var at = 0
        let start = isQuery ? leads.afterComments(0) : 0
        if onlyLeads {
            at = 0
        } else if isQuery, first > 0, leads.startsWithVerb(start) || Misspelt.isOne(text, start) {
            found = true
            at = hideQuery(0, isFirst: true)
        } else {
            let whole = wholeStatement(from: 0)
            if whole < first, !isAfterSentence(0, whole) {
                found = true
                at = hideQuery(whole, isBare: true, isFirst: true)
            }
        }
        while let lead = leads.next(at) {
            if isAfterSentence(at, lead.start) { return found }
            found = true
            if lead.kind == .engine {
                at = lastCloser(lead.end, lineEnd(lead.end))
                values.cover(lead.end + 1, at)
                continue
            }
            at = hideQuery(
                lead.end, lead.kind == .sequelize ? .sequelize : lead.kind == .django ? .django : .none, hasTexts: lead.kind == .gorm)
        }
        return found
    }

    /// What closes the row that opens there. The bracket of what is already hidden closes nothing.
    private func rowCloser(_ open: Int) -> Int? {
        guard let closer = QueryLog.closer(text[open]) else { return nil }
        var end = text.count
        while let at = text.last([closer], from: open + 1, to: end) {
            end = at - (Bytes.redacted.count - 1)
            guard end >= 0, text.has(Bytes.redacted, at: end) else { return at }
        }
        return nil
    }

    /// Only that, from the start to the end: `[app] (0.001) SELECT …` and `[2026-12-28] insert … ('ana')` are not.
    private func isWholeRow(_ open: Int) -> Bool {
        var end = text.count
        while let size = text.plainSpaceSize(before: end) { end -= size }
        let value = Reader(text, open + 1).afterSpaces
        guard end - 1 > value.at, rowCloser(open) == end - 1 else { return false }
        if QueryLog.opensItem.has[Int(text.bytes[value.at])] { return true }
        if QueryLog.words(of: value) { return true }
        let name = text.skip(QueryLog.name, from: value.at)
        return name > value.at && text[name] == Ascii.openParen
    }

    private static func words(of value: Reader) -> Bool {
        var reader = value
        return ["None", "True", "False", "nil", "null", "true", "false"].contains { reader.take($0) }
    }

    /// The start of a whole statement from there on, with nothing before it that says so.
    private func wholeStatement(from start: Int, isJoined: Bool = false) -> Int {
        let shape = StatementShape(text)
        var from = -1
        var at = StatementText.FirstWord.next(text, from: start)
        while at < text.count {
            if !Leads.isRepeated(text, at), startsPiece(at, isJoined) {
                if shape.isWhole(at) { return at }
                // only one of the first words starts with an `s`
                if text.bytes[at] | 0x20 == 0x73 {
                    if from < at { from = shape.table(after: at) }
                    if from < text.count, shape.isSelectWhole(from: from) { return at }
                }
            }
            at = StatementText.FirstWord.next(text, from: at + 1)
        }
        return at
    }

    /// Whether what is before is the beginning, a line, or what a logger writes (`DEBUG: `, `[db] `). Or, with
    /// `isJoined`, what joins one text to another: a list, a quote, a ` - `, Go's and Java's errors.
    private func startsPiece(_ start: Int, _ isJoined: Bool) -> Bool {
        var at = start
        for _ in 0...4 {
            guard let before = text[at - 1] else { return true }
            if QueryLog.beforeStatement.has[Int(before)] { return true }
            if text.has(QueryLog.closeComment, before: at) || text.has(QueryLog.writtenBreak, before: at) { return true }
            if isJoined, QueryLog.joins.has[Int(before)] || text.hasWord(QueryLog.causedBy, at: at - QueryLog.causedBy.count) {
                return true
            }
            if isJoined, before == Ascii.hyphen, text.plainSpaceSize(before: at - 1) != nil { return true }
            guard let size = text.plainSpaceSize(before: at) else { return false }
            at -= size
        }
        return false
    }

    // MARK: - The pieces

    /// The same with the logger's name to say it: an older SQLAlchemy's parameters, and the rows it read.
    private func row() -> Int? {
        var reader = Reader(text, 0).afterSpaces
        // after what is already hidden
        while text.has(Bytes.redacted, at: reader.at) { reader = Reader(text, reader.at + Bytes.redacted.count).afterSpaces }
        _ = reader.take("Row ")
        return QueryLog.closer(text[reader.at]) == nil || text.has(Bytes.redacted, at: reader.at) ? nil : reader.at
    }

    /// What closes the group that opens there: the last one of the line, since a value has them too.
    private func lastCloser(_ open: Int, _ to: Int) -> Int {
        QueryLog.closer(text[open]).flatMap { text.last([$0], from: open + 1, to: to) } ?? to
    }

    private func lineEnd(_ at: Int) -> Int { text.find([Ascii.newline], from: at) ?? text.count }

    fileprivate static func closer(_ open: UInt8?) -> UInt8? {
        switch open {
        case Ascii.openBracket: return Ascii.closeBracket
        case Ascii.openParen: return Ascii.closeParen
        case Ascii.openBrace: return Ascii.closeBrace
        default: return nil
        }
    }

    fileprivate static let verbs: [StaticString] = [
        "select", "insert", "replace", "merge", "update", "delete", "with", "call", "do", "create", "alter", "drop", "set",
        "show", "explain", "pragma", "truncate", "values", "exec", "execute", "begin",
    ]
    fileprivate static let args = Array("; args=".utf8)
    fileprivate static let alias = Array("; alias=".utf8)
    private static let separator = Array("; ".utf8)
    fileprivate static let closeComment = Array("*/".utf8)
    private static let writtenBreak = Array("\\n".utf8)
    fileprivate static let repeated = ["[SQL: ", "### SQL: ", "Failed query: "].map { Array($0.utf8) }
    private static let opensValue = ByteSet("\"0123456789{[-")
    private static let notInAlias = ByteSet(ByteSet.space + "'\"()[]{},;", starting: ByteSet.wideSpace)
    fileprivate static let engineEnd = ByteSet("]\n")
    private static let opensItem = ByteSet("\"'0123456789[({<-")
    private static let name = ByteSet("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789")
    private static let beforeStatement = ByteSet("\n:])>|")
    private static let joins = ByteSet(";,([\"'`")
    private static let causedBy = Array("caused by".utf8)
    private static let quotes = ByteSet("\"'`")
    private static let backslash = ByteSet("\\")
    /// A quote and the backslashes before it: with more of them, each one could be looked for to the end of the text.
    private static let longestQuote = 12

    // MARK: - The logger and the fields

    /// The loggers that only write queries, or where the queries go, by how their name starts.
    private static let loggers = [
        "django.db.backends", "sqlalchemy.engine", "org.hibernate.sql", "org.hibernate.sql_slow", "org.hibernate.type",
        "org.hibernate.orm.jdbc", "microsoft.entityframeworkcore.database.command", "activerecord", "ecto", "gorm", "prisma",
        "typeorm", "sequelize", "knex", "drizzle", "doctrine",
    ]

    /// Whether this is the name of the logger of an ORM's queries.
    static func isLogger(_ name: String?) -> Bool {
        guard let lower = name?.lowercased() else { return false }
        return loggers.contains { lower == $0 || lower.hasPrefix($0 + ".") || lower.hasPrefix($0 + ":") }
    }

    /// The last is the row, in what Sequelize gives its logger.
    private static let binds: Set<String> = [
        "params", "parameters", "binds", "bind", "bindings", "args", "values", "replacements", "instance",
    ]
    private static let queries: Set<String> = ["sql", "query", "statement", "raw"]

    /// Whether the field is the one with a query's parameters.
    static func isBind(_ name: String) -> Bool { binds.contains(name.lowercased()) }

    /// Whether the field is the one with the query.
    static func isField(_ name: String) -> Bool { queries.contains(name.lowercased()) }

    /// The piece of a query alone (`where`, in what Sequelize gives its logger), without its values.
    static func hidePiece(_ text: String) -> String {
        let bytes = Bytes(Array(text.utf8))
        var values = StatementText.Values(bytes)
        _ = values.read(from: 0, to: bytes.count)
        return values.found.isEmpty ? text : String(decoding: bytes.hiding(values.found).bytes, as: UTF8.self)
    }

    /// Whether the object has a query, with its parameters beside it. Sequelize's has them alone, and is known by its two
    /// flags.
    static func hasQuery(_ members: some Sequence<(String, JSON)>) -> Bool {
        let mayBeWrong = isGORM(members)
        var flags = 0
        for (name, value) in members {
            if (name == "plain" || name == "raw") && value.bool != nil { flags += 1 }
            if isField(name), let text = value.string, startsStatement(text, mayBeWrong) { return true }
        }
        return flags >= 2
    }

    private static func startsStatement(_ text: String, _ mayBeWrong: Bool = false) -> Bool {
        let bytes = Bytes(Array(text.utf8))
        var leads = Leads(bytes, isQuery: false)
        let start = leads.afterComments(0)
        return leads.isStatement(start) || (mayBeWrong && Misspelt.isOne(bytes, start))
    }

    /// Whether it is what GORM gives a structured logger: `{duration: "0.387ms", rows: 2, sql: "…"}`.
    static func isGORM(_ members: some Sequence<(String, JSON)>) -> Bool {
        var found = 0
        for (name, value) in members where name == "rows" || name == "duration" || (name == "sql" && value.string != nil) { found += 1 }
        return found == 3
    }

    /// Whether an item's message is a query that waits for its parameters: Laravel's `select … where "email" = ?`, which
    /// has them in the fields beside it (`isListed`).
    static func waitsForParameters(_ message: String?) -> Bool {
        guard let message else { return false }
        let text = Bytes(Array(message.utf8))
        return text.placeholder(from: 0) < text.count && startsStatement(message)
    }

    /// Whether the field has the parameters of the query in the message: numbered, or a list of them.
    static func isListed(_ name: String, _ value: JSON) -> Bool {
        if isNumbered(name) { return true }
        guard name.lowercased() == "context" else { return false }
        switch value {
        case .array: return true
        case .object(let members): return members.allSatisfy { isNumbered($0.0) }
        default: return false
        }
    }

    private static func isNumbered(_ name: String) -> Bool { 1...9 ~= name.utf8.count && name.utf8.allSatisfy(Ascii.isDigit) }
}

/// `selct 'ana'`: a database repeats it, and the ORM logs it, only where something else says that it is a query.
enum Misspelt {
    private static let words = ["select", "insert", "update", "delete"].map { Array($0.utf8) }
    /// One letter away from them too, and words of an app: `elect`, `invert 5 images`, `updated 5 users`.
    private static let another = Set(
        ["elect", "invert", "inset"].map { Array($0.utf8) } + words.flatMap { word in "sdr".utf8.map { word + [$0] } })
    private static let letters = ByteSet("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")

    static func isOne(_ text: Bytes, _ start: Int) -> Bool {
        var reader = Reader(text, start)
        _ = reader.spaces(0...20)
        let end = text.skip(letters, from: reader.at)
        guard 5...7 ~= end - reader.at, text.plainSpace(end) > 0 else { return false }
        let word = text.bytes[reader.at..<end].map { $0 | 0x20 }
        return !another.contains(word) && words.contains { isNear(word, $0) }
    }

    /// Whether it is the other with one letter missing, added or changed, or with two neighbours swapped.
    private static func isNear(_ word: [UInt8], _ other: [UInt8]) -> Bool {
        if word == other || abs(word.count - other.count) > 1 { return false }
        let same = zip(word, other).prefix { $0 == $1 }.count
        if word.count < other.count { return word.dropFirst(same) == other.dropFirst(same + 1) }
        if word.count > other.count { return word.dropFirst(same + 1) == other.dropFirst(same) }
        if word.dropFirst(same + 1) == other.dropFirst(same + 1) { return true }
        return same + 1 < word.count && word[same] == other[same + 1] && word[same + 1] == other[same]
            && word.dropFirst(same + 2) == other.dropFirst(same + 2)
    }
}

// MARK: - Before the query

/// Where each log of a query starts, from a place on, which only goes forward: at what the ORM writes before the query, or
/// before its parameters (SQLAlchemy). One with no query after it, where an app may write it, is not one.
private struct Leads {
    private let text: Bytes
    private let isQuery: Bool
    private var values: StatementText.Values
    private var comments = Search()
    private var alias = Search()
    private var args = Search()
    private var query: Lead?
    private var isOver = false
    private var parameters: Lead?
    private var hasEngine = true

    init(_ text: Bytes, isQuery: Bool) {
        self.text = text
        self.isQuery = isQuery
        values = StatementText.Values(text)
    }

    mutating func next(_ at: Int) -> Lead? {
        if !isOver, query.map({ $0.start < at }) ?? true {
            query = nextQuery(at)
            isOver = query == nil
        }
        if hasEngine, parameters.map({ $0.start < at }) ?? true {
            parameters = engine(at)
            hasEngine = parameters != nil
        }
        guard let query, let parameters else { return query ?? parameters }
        return query.start < parameters.start ? query : parameters
    }

    private mutating func nextQuery(_ from: Int) -> Lead? {
        var at = from
        while let lead = Lead.next(text, from: at) {
            at = lead.end
            if startsQuery(lead) { return lead }
        }
        return nil
    }

    private mutating func startsQuery(_ lead: Lead) -> Bool {
        if Leads.isRepeated(text, lead.end) { return false }
        if lead.kind == .certain || lead.kind == .gorm { return true }
        let start = afterComments(lead.end)
        if values.isStatement(start) || Misspelt.isOne(text, start) { return true }
        if lead.kind == .django, alias.next(start, { [text] in text.find(QueryLog.alias, from: $0) ?? text.count }) < text.count {
            return true
        }
        guard startsWithVerb(start) else { return false }
        return isQuery || lead.kind == .sequelize || lead.kind == .sqlite
            || (lead.kind == .django && args.next(start) { [text] in text.find(QueryLog.args, from: $0) ?? text.count } < text.count)
    }

    mutating func isStatement(_ at: Int) -> Bool { values.isStatement(at) }

    /// A library's error, whose statement ends where it says.
    static func isRepeated(_ text: Bytes, _ at: Int) -> Bool { QueryLog.repeated.contains { text.has($0, before: at) } }

    /// Any of the words a query starts with, for a log that is known to be of one.
    func startsWithVerb(_ start: Int) -> Bool {
        Reader(text, start).afterSpaces.isWord(QueryLog.verbs)
    }

    /// What comes after the comments there: some libraries write them before the statement.
    mutating func afterComments(_ start: Int) -> Int {
        var from = start
        while true {
            var reader = Reader(text, from)
            _ = reader.spaces(0...20)
            guard reader.take("/*") else { return from }
            let end = comments.next(reader.at) { [text] in text.find(QueryLog.closeComment, from: $0) ?? text.count }
            if end == text.count { return from }
            from = end + QueryLog.closeComment.count
        }
    }

    /// The parameters of SQLAlchemy, in a log of their own: `[generated in 0.00012s] ('ana', 41)`. Its end is where they open.
    private func engine(_ from: Int) -> Lead? {
        var next = from
        while let at = text.find([Ascii.openBracket], from: next) {
            next = at + 1
            var reader = Reader(text, next)
            let isDialect = reader.take("dialect ")
            if isDialect {
                guard reader.notSpaces(1...100), reader.take(" does not support caching") else { continue }
            } else if !["generated in", "cached since", "insertmanyvalues", "no key", "caching disabled", "raw sql"].contains(where: {
                reader.take($0)
            }) {
                continue
            }
            if reader.take(" ") {
                let end = text.first(of: QueryLog.engineEnd, from: reader.at)
                guard 1...200 ~= text.characters(reader.at, end) else { continue }
                reader.at = end
            }
            if reader.take("] "), QueryLog.closer(text[reader.at]) != nil { return Lead(kind: .engine, start: at, end: reader.at) }
        }
        return nil
    }
}

/// What an ORM writes before a query.
private struct Lead {
    enum Kind {
        /// Nothing else is written after it.
        case certain
        /// GORM, the same, whose values may be between double quotes.
        case gorm
        /// SQLite, which did not understand the statement: it comes in the next line, or in GRDB's error between backticks.
        case sqlite
        /// Sequelize, which writes the parameters after the query with nothing around them: `…; "ana", 41`.
        case sequelize
        /// `(0.001) SELECT …; args=('ana',); alias=default`
        case django
        /// What an app may write too: only before a statement.
        case maybe
        /// SQLAlchemy, before the parameters in a log of their own. It ends where they open.
        case engine
    }

    let kind: Kind
    let start: Int
    let end: Int

    static func next(_ text: Bytes, from: Int) -> Lead? {
        var at = text.first(of: initials, from: from)
        while at < text.count {
            if let lead = Lead.at(text, at) { return lead }
            at = text.first(of: initials, from: at + 1)
        }
        return nil
    }

    private static let initials = ByteSet("Q[ptC_E(qHS\"nw0123456789")

    private static func at(_ text: Bytes, _ at: Int) -> Lead? {
        var reader = Reader(text, at)
        switch text.bytes[at] {
        case 0x51:
            if let end = ecto(text, at) { return Lead(kind: .certain, start: at, end: end) }
            return query(reader)
        case 0x71: return query(reader)
        case Ascii.openBracket:
            if reader.take("[Hibernate] ") { return Lead(kind: .maybe, start: at, end: reader.at) }
            // GORM
            guard reader.take("["), reader.decimal(), reader.take("ms] [rows:") else { return nil }
            _ = reader.take("-")
            return reader.take(.digits, 0...18) && reader.take("] ") ? Lead(kind: .gorm, start: at, end: reader.at) : nil
        case 0x70: return reader.take("prisma:query ") ? Lead(kind: .certain, start: at, end: reader.at) : nil
        case 0x74:
            guard reader.take("typeorm:query:"), reader.take("log ") || reader.take("error ") || reader.take("slow ") else { return nil }
            return Lead(kind: .certain, start: at, end: reader.at)
        case 0x43:
            // EF Core
            guard reader.take("CommandTimeout='"), reader.take(.digits, 1...9), reader.take("']") else { return nil }
            _ = reader.spaces(0...4)
            return Lead(kind: .certain, start: at, end: reader.at)
        case Ascii.quote:
            guard reader.take("\": syntax error"), reader.take("\n") || reader.take("\\n") else { return nil }
            return Lead(kind: .sqlite, start: at, end: reader.at)
        case 0x77: return text.startsWord(at) && reader.take("while executing `") ? Lead(kind: .sqlite, start: at, end: reader.at) : nil
        case 0x6E: return text.startsWord(at) ? missing(reader) : nil
        case 0x5F: return knex(reader)
        case 0x45: return sequelize(reader)
        case Ascii.openParen:
            guard reader.take("("), reader.take(.digits, 1...9) else { return nil }
            var django = reader
            if django.take("."), django.take(.digits, 3...3), django.take(") ") { return Lead(kind: .django, start: at, end: django.at) }
            // Rails: `User Load (0.5ms)  SELECT …`
            if reader.take("."), !reader.take(.digits, 1...9) { return nil }
            return reader.take("ms)") && reader.spaces(1...4) ? Lead(kind: .maybe, start: at, end: reader.at) : nil
        case 0x48: return reader.take("Hibernate: ") ? Lead(kind: .maybe, start: at, end: reader.at) : nil
        case 0x53:
            guard text.startsWord(at) else { return nil }
            if reader.take("Slow query took ") {
                guard reader.take(.digits, 1...18), reader.take(" milliseconds [") else { return nil }
            } else {
                // Hibernate 5
                guard reader.take("SlowQuery: "), reader.take(.digits, 1...18), reader.take(" milliseconds. SQL: '") else { return nil }
            }
            return Lead(kind: .maybe, start: at, end: reader.at)
        default:
            // beyond the contract: GRDB's trace, `0.001s SELECT …`
            guard text.startsWord(at), reader.take(.digits, 1...9), reader.take("."), reader.take(.digits, 3...3), reader.take("s ")
            else { return nil }
            return Lead(kind: .maybe, start: at, end: reader.at)
        }
    }

    /// Ecto: `QUERY OK source="users" db=0.5ms idle=12.3ms`, and the query in the next line.
    private static func ecto(_ text: Bytes, _ at: Int) -> Int? {
        var reader = Reader(text, at)
        guard reader.take("QUERY OK") || reader.take("QUERY ERROR") else { return nil }
        let line = text.find([Ascii.newline], from: reader.at) ?? text.count
        var hasTime = false
        var next = reader.at
        while !hasTime, let time = text.find(time, from: next, to: min(line, text.forward(from: reader.at, 300) + time.count, text.count)) {
            hasTime = text[time + Lead.time.count].map(Ascii.isDigit) ?? false
            next = time + 1
        }
        guard hasTime else { return nil }
        let far = text.forward(from: reader.at, 500)
        var end = reader.at
        while end <= far, let byte = text[end] {
            if byte == Ascii.newline { return end + 1 }
            if byte == Ascii.backslash, text[end + 1] == 0x6E { return end + 2 }
            if byte == Ascii.space {
                for word in verbs where text.hasWord(word, at: end + 1) && text.plainSpace(end + 1 + word.count) > 0 { return end + 1 }
            }
            end += 1
        }
        return nil
    }

    private static let time = Array(" db=".utf8)
    private static let verbs = ["select", "insert", "update", "delete", "with"].map { Array($0.utf8) }

    /// TypeORM and Drizzle: `query: `, `Query failed: `.
    private static func query(_ start: Reader) -> Lead? {
        let at = start.at
        var reader = start
        guard reader.text.startsWord(reader.at), reader.take("Query") || reader.take("query") else { return nil }
        _ = reader.take(" failed") || reader.take(" is slow")
        return reader.take(": ") ? Lead(kind: .maybe, start: at, end: reader.at) : nil
    }

    /// SQLite, with the statement in the next line: `no such function: pg_sleep`.
    private static func missing(_ start: Reader) -> Lead? {
        var reader = start
        guard reader.take("no such "),
            reader.take("function: ") || reader.take("table: ") || reader.take("column: ") || reader.take("module: ")
        else { return nil }
        let name = reader.at
        reader.at = reader.text.first(of: lineEnd, from: name, to: min(name + 1200, reader.text.count))
        guard reader.at > name, reader.take("\n") || reader.take("\\n") else { return nil }
        return Lead(kind: .maybe, start: start.at, end: reader.at)
    }

    private static let lineEnd = ByteSet("\n\\")

    /// knex's debug, up to its `sql: '`.
    private static func knex(_ start: Reader) -> Lead? {
        let at = start.at
        var reader = start
        guard reader.take("__knexQueryUid") else { return nil }
        if !reader.quote() { _ = reader.take("\\") }
        guard reader.take(":") else { return nil }
        _ = reader.take(" ")
        guard reader.quote(), reader.take(uid, 1...50), reader.quote(), reader.take(",") else { return nil }
        _ = reader.spaces(0...20)
        _ = reader.quote()
        guard reader.take("sql") else { return nil }
        _ = reader.quote()
        guard reader.take(":") else { return nil }
        _ = reader.take(" ")
        if !reader.quote() {
            _ = reader.take("\\")
            guard reader.take("`") else { return nil }
        }
        return Lead(kind: .certain, start: at, end: reader.at)
    }

    private static func sequelize(_ start: Reader) -> Lead? {
        let at = start.at
        var reader = start
        guard reader.take("Execut"), reader.take("ing (") || reader.take("ed (") else { return nil }
        guard reader.take("default") || reader.take(hexadecimal, 36...36), reader.take("): ") else { return nil }
        return Lead(kind: .sequelize, start: at, end: reader.at)
    }

    private static let uid = ByteSet("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789-")
    private static let hexadecimal = ByteSet("0123456789abcdef-")
}

/// The colours of a terminal, also written out: some libraries put them in the middle of the query.
enum Colors {
    /// The text without them, or `nil` when it has none.
    static func strip(_ text: Bytes) -> Bytes? {
        var out: [UInt8] = []
        var from = 0
        var next = 0
        while let at = text.find([Ascii.openBracket], from: next) {
            next = at + 1
            guard let start = escape(text, at) else { continue }
            var reader = Reader(text, at + 1)
            _ = reader.take(codes, 0...20)
            guard start >= from, reader.take("m") || reader.take("M") else { continue }
            out += text.bytes[from..<start]
            from = reader.at
        }
        return from == 0 ? nil : Bytes(out + text.bytes[from...])
    }

    private static func escape(_ text: Bytes, _ end: Int) -> Int? {
        if text[end - 1] == 0x1B { return end - 1 }
        for mark in written where text[end - mark.count] == Ascii.backslash && text.hasWord(mark, at: end - mark.count) {
            return end - mark.count
        }
        return nil
    }

    private static let written = ["\\u001b", "\\x1b", "\\e", "\\033"].map { Array($0.utf8) }
    private static let codes = ByteSet("0123456789;")
}

// MARK: - The clues

extension QueryLog {
    /// What a text with a query has, by the first letter: the word of a statement, or of what an ORM writes. And what
    /// MongoDB calls a value.
    static let clues: [[Word]] = {
        var clues = [[Word]](repeating: [], count: 256)
        for word in [
            "select", "insert", "update", "delete", "replace", "merge", "with", "cast(", "call ", "do ", "create ", "alter ", "execut",
            "hibernate", "query", "failingdocumentid", "consideredvalue", "does not appear to be", "unable to encode",
        ] {
            let first: UInt8 = word.utf8.first ?? 0
            for either in [first, first & 0xDF] { clues[Int(either)].append(Word(word)) }
        }
        return clues
    }()
}

/// What is looked for from a place on, and where it is: one already found further on is not looked for again. Without
/// this, a text with the same beginning thousands of times would be read to the end each time.
struct Search {
    private var at = -1

    mutating func next(_ from: Int, _ find: (Int) -> Int) -> Int {
        if at < from { at = find(from) }
        return at
    }
}

/// Reads a text forward, one piece at a time. Each one says whether the piece is there, and goes past it.
struct Reader {
    let text: Bytes
    var at: Int

    init(_ text: Bytes, _ at: Int) {
        self.text = text
        self.at = at
    }

    mutating func take(_ mark: StaticString) -> Bool {
        let count = mark.utf8CodeUnitCount
        guard at + count <= text.count else { return false }
        for i in 0..<count where text.bytes[at + i] != mark.utf8Start[i] { return false }
        at += count
        return true
    }

    /// As many of these as there are, up to the most of them.
    mutating func take(_ set: ByteSet, _ count: ClosedRange<Int>) -> Bool {
        let start = at
        while at - start < count.upperBound, let byte = text[at], set.has[Int(byte)] { at += 1 }
        return at - start >= count.lowerBound
    }

    mutating func spaces(_ count: ClosedRange<Int>) -> Bool {
        var found = 0
        while found < count.upperBound, case let size = text.plainSpace(at), size > 0 {
            at += size
            found += 1
        }
        return found >= count.lowerBound
    }

    mutating func notSpaces(_ count: ClosedRange<Int>) -> Bool {
        let start = at
        while at < text.count, text.plainSpace(at) == 0 { at += 1 }
        return count ~= text.characters(start, at)
    }

    /// A number of up to nine digits, with a dot and as many or with none.
    mutating func decimal() -> Bool {
        guard take(.digits, 1...9) else { return false }
        return !take(".") || take(.digits, 1...9)
    }

    /// A quote, with a backslash before it or with none.
    mutating func quote() -> Bool {
        let quote = text[at] == Ascii.backslash ? at + 1 : at
        guard let byte = text[quote], Ascii.isQuote(byte) else { return false }
        at = quote + 1
        return true
    }

    /// After the spaces there.
    var afterSpaces: Reader {
        var reader = self
        _ = reader.spaces(0...Int.max)
        return reader
    }

    /// Whether one of the words is there, in any case, and ends there.
    func isWord(_ words: [StaticString]) -> Bool {
        words.contains { word in
            let end = at + word.utf8CodeUnitCount
            guard end <= text.count, !text.isInName(end) else { return false }
            return (0..<word.utf8CodeUnitCount).allSatisfy { text.bytes[at + $0] | 0x20 == word.utf8Start[$0] }
        }
    }
}

extension Bytes {
    private static let inName = ByteSet("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789")

    /// Whether a letter, a digit or a `_` is there, of ASCII.
    func isInName(_ at: Int) -> Bool { self[at].map { Bytes.inName.has[Int($0)] } ?? false }

    /// Whether what is there is not the middle of a word.
    func startsWord(_ at: Int) -> Bool { !isInName(at - 1) }

    /// How many characters there are between two places, for each may have many bytes.
    func characters(_ from: Int, _ to: Int) -> Int { bytes[from..<to].reduce(0) { $1 & 0xC0 == 0x80 ? $0 : $0 + 1 } }

    /// That many characters after, or the end of the text.
    func forward(from: Int, _ characters: Int) -> Int {
        var at = from
        var left = characters
        while at < count, left > 0 {
            at += 1
            while at < count, bytes[at] & 0xC0 == 0x80 { at += 1 }
            left -= 1
        }
        return at
    }

    /// The size of the space before that place, or `nil`.
    func plainSpaceSize(before at: Int) -> Int? { (1...3).first { plainSpace(at - $0) == $0 } }

    /// Where the next mark of a parameter is (`?`, `$1`, `%s`, `%(name)s`, `:name`, `@name`), or the end of the text.
    func placeholder(from: Int) -> Int {
        var at = first(of: Bytes.placeholders, from: from)
        while at < count, !isPlaceholder(at) { at = first(of: Bytes.placeholders, from: at + 1) }
        return at
    }

    private func isPlaceholder(_ at: Int) -> Bool {
        let next = self[at + 1]
        switch bytes[at] {
        case 0x3F: return true
        case Ascii.dollar: return next.map(Ascii.isDigit) ?? false
        case 0x25: return next.map { $0 | 0x20 } == 0x73 || (next == Ascii.openParen && isInName(at + 2))
        case 0x40: return isInName(at + 1)
        default:
            guard let next, Ascii.isSmall(next | 0x20) else { return false }
            return plainSpaceSize(before: at) != nil || (self[at - 1].map { Bytes.beforeName.has[Int($0)] } ?? false)
        }
    }

    private static let placeholders = ByteSet("?$%:@")
    private static let beforeName = ByteSet("(=,")

    /// The text with `[redacted]` in place of each range. One rule may hide again what another one hid, or a piece of it.
    func hiding(_ ranges: [Range<Int>]) -> Bytes {
        var out: [UInt8] = []
        out.reserveCapacity(count)
        var from = 0
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if range.lowerBound < from {
                from = max(from, range.upperBound)
                continue
            }
            out += bytes[from..<range.lowerBound]
            out += Bytes.redacted
            from = range.upperBound
        }
        return Bytes(out + bytes[from...])
    }
}
