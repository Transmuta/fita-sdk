import Foundation

/// What a statement starts with (`statements_about`, in `contract/driver_text.json`). The first word is not enough: an
/// app also writes "select a plan" and "update the app".
///
/// A space may be written out, as `\n`, and there are at most 20 in a row. A letter may be a capital one.
struct StatementShape {
    private let text: Bytes
    /// What was looked for from a place on, and where it is: a text with the same beginning thousands of times is read
    /// once.
    private var tables = Next()
    private var sets = Next()
    private var passwords = Next()

    private struct Next {
        var from = 0
        var at = -1
    }

    init(_ text: Bytes) { self.text = text }

    /// Whether one starts there. The table of a `select` comes `before` what follows the statement.
    mutating func starts(_ from: Int, before: Int) -> Bool {
        guard let at = skip(from), let first = text[at] else { return false }
        // the first letter turns almost every text away
        switch first | 0x20 {
        case 0x73: return word(.select, at).map { isSelect($0, before: before) } ?? false
        case 0x69: return word(.insert, at).map(isInsert) ?? false
        case 0x72: return word(.replace, at).map(isInto) ?? false
        case 0x6D: return word(.merge, at).flatMap { word(.into, spaced($0)) }.map { hasTable($0, then: [.using]) } ?? false
        case 0x75: return word(.update, at).map { isUpdate($0) } ?? false
        case 0x64:
            return word(.delete, at).flatMap { word(.from, spaced($0)) }
                .map { hasTable($0, then: [.where, .using, .order, .limit, .returning]) } ?? false
        case 0x77: return word(.with, at).map(isWith) ?? false
        case 0x61: return word(.alter, at).map { isUser($0) } ?? false
        case 0x63: return word(.call, at).map(isCall) ?? word(.create, at).map { isUser($0) } ?? false
        default: return false
        }
    }

    /// The words that say it is one.
    private struct Keyword: Sendable {
        let bytes: [UInt8]

        init(_ word: String) { bytes = Array(word.utf8) }

        static let select = Keyword("select")
        static let insert = Keyword("insert")
        static let replace = Keyword("replace")
        static let merge = Keyword("merge")
        static let into = Keyword("into")
        static let update = Keyword("update")
        static let delete = Keyword("delete")
        static let from = Keyword("from")
        static let with = Keyword("with")
        static let alter = Keyword("alter")
        static let call = Keyword("call")
        static let create = Keyword("create")
        static let `as` = Keyword("as")
        static let user = Keyword("user")
        static let role = Keyword("role")
        static let recursive = Keyword("recursive")
        static let not = Keyword("not")
        static let materialized = Keyword("materialized")
        static let set = Keyword("set")
        static let using = Keyword("using")
        static let `where` = Keyword("where")
        static let order = Keyword("order")
        static let limit = Keyword("limit")
        static let returning = Keyword("returning")
        static let values = Keyword("values")
        static let `default` = Keyword("default")
        static let overriding = Keyword("overriding")
        static let password = Keyword("password")
        static let identified = Keyword("identified")
    }

    // MARK: - Each one

    /// `insert or ignore into users (…`
    private func isInsert(_ end: Int) -> Bool {
        var end = end
        for _ in 0...3 {
            guard let at = spaced(end) else { return false }
            if word(.into, at) != nil, isInto(end) { return true }
            end = text.skip(StatementShape.name, from: at)
            guard 1...20 ~= end - at else { return false }
        }
        return false
    }

    private func isInto(_ end: Int) -> Bool {
        guard let into = word(.into, spaced(end)) else { return false }
        let next: [Keyword] = [.as, .values, .select, .with, .default, .set, .overriding]
        return tableEnds(into).contains { end in
            skip(end).map { text[$0] == Ascii.openParen || hasWhole(next, $0) } ?? false
        }
    }

    /// The table, an alias or none, and then one of the words.
    private func hasTable(_ from: Int, then words: [Keyword]) -> Bool {
        tableEnds(from).contains { end in
            guard let at = spaced(end) else { return false }
            if hasWhole(words, at) { return true }
            let names = [at, word(.as, at).flatMap(spaced)].compactMap { $0 }
            return names.contains { name in
                let end = text.skip(StatementShape.name, from: name)
                return 1...60 ~= end - name && (spaced(end).map { hasWhole(words, $0) } ?? false)
            }
        }
    }

    /// `update users set name = `: the `set` is near, and on the same line.
    private mutating func isUpdate(_ end: Int) -> Bool {
        let from = gaps(end)
        guard let first = from.first else { return false }
        var next = first + 1
        while true {
            sets = find(sets, next, StatementShape.initialS, StatementShape.setSpace)
            if sets.at >= text.count { return false }
            // the spaces before it may start at any of them
            let near = spaces(before: sets.at).map { isNear(from, $0) }
            if near.contains(true) { return true }
            if near.allSatisfy({ $0 == nil }) { return false }
            next = sets.at + 1
        }
    }

    /// `create user ana password`, `alter role ana identified by`
    private mutating func isUser(_ end: Int) -> Bool {
        guard let at = spaced(end), let what = word(.user, at) ?? word(.role, at) else { return false }
        let from = gaps(what)
        guard let first = from.first else { return false }
        var next = first + 1
        while true {
            passwords = find(passwords, next, StatementShape.initialPassword, StatementShape.isPassword)
            guard passwords.at < text.count, let near = isNear(from, passwords.at) else { return false }
            if near { return true }
            next = passwords.at + 1
        }
    }

    /// Whether there is something from one of the places to `end`, on the same line and near. `nil` when it is past
    /// that, and so is anything after it.
    private func isNear(_ from: [Int], _ end: Int) -> Bool? {
        guard let start = from.last(where: { $0 < end }) else { return false }
        if end - start > 4 * StatementShape.far { return nil }
        var count = 0
        for byte in text.bytes[start..<end] {
            if byte == Ascii.newline { return start == from.last ? nil : false }
            if byte & 0xC0 != 0x80 { count += 1 }
        }
        return count <= StatementShape.far ? true : nil
    }

    /// `with recursive a (b) as not materialized (`
    private func isWith(_ end: Int) -> Bool {
        let names = [end, word(.recursive, spaced(end))].compactMap { $0 }
        return names.contains { name in
            tableEnds(name).contains { end in
                guard let at = skip(end) else { return false }
                if isAs(at) { return true }
                guard text[at] == Ascii.openParen else { return false }
                let close = text.first(of: StatementShape.parentheses, from: at + 1)
                guard text[close] == Ascii.closeParen, 1...1000 ~= characters(at + 1, close) else { return false }
                return skip(close + 1).map(isAs) ?? false
            }
        }
    }

    private func isAs(_ at: Int) -> Bool {
        guard let end = word(.as, at), let next = skip(end) else { return false }
        if text[next] == Ascii.openParen { return true }
        let what = word(.not, next).flatMap(spaced) ?? next
        return word(.materialized, what).flatMap { skip($0) }.map { text[$0] == Ascii.openParen } ?? false
    }

    private func isCall(_ end: Int) -> Bool {
        guard let at = spaced(end) else { return false }
        let end = text.skip(StatementShape.dotted, from: at)
        return 1...300 ~= end - at && text[end] == Ascii.openParen
    }

    // MARK: - A select

    private mutating func isSelect(_ end: Int, before: Int) -> Bool {
        guard text.space(end) > 0 else { return false }
        if let at = spaced(end), isSelected(at) { return true }
        tables = find(tables, end, StatementShape.initialF, StatementShape.fromSpace)
        return tables.at < before
    }

    /// What it starts with when it reads from no table: a literal, a function or an operation.
    private func isSelected(_ at: Int) -> Bool {
        guard let first = text[at] else { return false }
        if StatementShape.opens.has[Int(first)] { return true }
        if first == Ascii.backslash { return text[at + 1].map { StatementShape.opens.has[Int($0)] } ?? false }
        if first == Ascii.openParen {
            guard let at = skip(at + 1), let next = text[at] else { return false }
            return Ascii.isQuote(next) || Ascii.isDigit(next) || next == Ascii.openParen || hasWhole([.select], at)
        }
        let end = text.skip(StatementShape.dotted, from: at)
        guard end > at, end - at <= 301, let next = skip(end) else { return false }
        let isTyped = text[next] == Ascii.colon && text[next + 1] == Ascii.colon
        if isTyped { return end - at <= 300 || Ascii.isDigit(first) }
        guard let sign = text[next] else { return false }
        if Ascii.isDigit(first) {
            if sign == Ascii.comma || sign == Ascii.closeParen { return true }
            if next > end {
                if hasWhole([.as], next) { return true }
                if StatementShape.operators.has[Int(sign)], let at = spaced(next + 1), let what = text[at],
                    Ascii.isQuote(what) || Ascii.isDigit(what)
                {
                    return true
                }
            }
        }
        if end - at > 300 { return false }
        if StatementShape.afterName.has[Int(sign)] || (sign == 0x21 && text[next + 1] == Ascii.equals) { return true }
        return next > end && sign != 0x2D && (StatementShape.operators.has[Int(sign)] || sign == 0x7E) && text.space(next + 1) > 0
    }

    // MARK: - What is looked for further on

    /// The next place with one of the initials where `isOne`, unless the last search already says it.
    private func find(_ last: Next, _ from: Int, _ initials: ByteSet, _ isOne: (StatementShape) -> (Int) -> Int?) -> Next {
        if last.from <= from, last.at >= from { return last }
        var at = text.first(of: initials, from: from)
        while at < text.count {
            if let found = isOne(self)(at), found >= from { return Next(from: from, at: found) }
            at = text.first(of: initials, from: at + 1)
        }
        return Next(from: from, at: text.count)
    }

    /// ` from users`: where the space before it is.
    private func fromSpace(_ at: Int) -> Int? {
        let space = text.spaceSize(before: at)
        guard space > 0, let end = word(.from, at) else { return nil }
        return gaps(end).contains { text[$0].map { StatementShape.table.has[Int($0)] } ?? false } ? at - space : nil
    }

    /// The `set` of ` set name =`.
    private func setSpace(_ at: Int) -> Int? {
        guard text.spaceSize(before: at) > 0, let end = word(.set, at) else { return nil }
        let isOne = gaps(end).contains { name in
            let end = text.firstOrSpace(of: StatementShape.nameEnd, from: name)
            return end > name && characters(name, end) <= StatementShape.far && (skip(end).map { text[$0] == Ascii.equals } ?? false)
        }
        return isOne ? at : nil
    }

    private func isPassword(_ at: Int) -> Int? { hasWhole([.password, .identified], at) ? at : nil }

    // MARK: - The pieces

    /// After the spaces there, 20 at most, or none.
    private func skip(_ at: Int) -> Int? {
        var at = at
        for _ in 0...StatementShape.most {
            let size = text.space(at)
            if size == 0 { return at }
            at += size
        }
        return nil
    }

    /// The same, with one at least.
    private func spaced(_ at: Int) -> Int? { text.space(at) > 0 ? skip(at) : nil }

    /// After each of the spaces there. What comes next may start with a backslash, as the space may.
    private func gaps(_ at: Int) -> [Int] {
        var found: [Int] = []
        var at = at
        while found.count < StatementShape.most {
            let size = text.space(at)
            if size == 0 { break }
            at += size
            found.append(at)
        }
        return found
    }

    /// Where each of the spaces before it starts, from the nearest one.
    private func spaces(before at: Int) -> [Int] {
        var found: [Int] = []
        var at = at
        while found.count < StatementShape.most {
            let size = text.spaceSize(before: at)
            if size == 0 { break }
            at -= size
            found.append(at)
        }
        return found
    }

    /// After the word, when it is there.
    private func word(_ word: Keyword, _ at: Int?) -> Int? {
        guard let at, text.hasWord(word.bytes, at: at) else { return nil }
        return at + word.bytes.count
    }

    /// Whether one of the words is there, and ends there.
    private func hasWhole(_ words: [Keyword], _ at: Int) -> Bool {
        words.contains { one in word(one, at).map { !(text[$0].map { StatementShape.name.has[Int($0)] } ?? false) } ?? false }
    }

    /// Where a table may end, after the spaces before it: `"public"."full name"`, users, `` `shop`.`users` ``, [users].
    private func tableEnds(_ end: Int) -> [Int] {
        Array(Set(gaps(end).flatMap(table))).sorted()
    }

    private func table(_ from: Int) -> [Int] {
        var found: [Int] = []
        var at = from
        while found.count < StatementShape.far, let byte = text[at] {
            switch byte {
            case Ascii.openParen: return found
            case Ascii.quote, Ascii.backtick, Ascii.openBracket:
                let close = byte == Ascii.openBracket ? Ascii.closeBracket : byte
                guard let end = text.find([close], from: at + 1, to: min(at + 402, text.count)), 1...100 ~= characters(at + 1, end),
                    text.find([Ascii.newline], from: at + 1, to: end) == nil
                else { return found }
                at = end + 1
            default:
                if text.plainSpace(at) > 0 { return found }
                at += 1
                while let next = text[at], next & 0xC0 == 0x80 { at += 1 }
            }
            found.append(at)
        }
        return found
    }

    /// How many there are between two places, for each may have many bytes.
    private func characters(_ from: Int, _ to: Int) -> Int {
        text.bytes[from..<to].reduce(0) { $1 & 0xC0 == 0x80 ? $0 : $0 + 1 }
    }

    private static let most = 20
    private static let far = 300
    private static let alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_"
    private static let name = ByteSet(alphabet + "0123456789")
    private static let dotted = ByteSet(alphabet + "0123456789.")
    private static let nameEnd = ByteSet(ByteSet.space + "=", starting: ByteSet.wideSpace)
    private static let parentheses = ByteSet("()")
    /// What a table starts with.
    private static let table = ByteSet(alphabet + "\"`[(\\", notASCII: true)
    /// What a literal starts with.
    private static let opens = ByteSet("'\"$")
    private static let operators = ByteSet("+*/%-")
    private static let afterName = ByteSet(",(=<>|")
    private static let initialF = ByteSet("fF")
    private static let initialS = ByteSet("sS")
    private static let initialPassword = ByteSet("pPiI")
}

extension Bytes {
    /// The size of the space there, which may be written out, as `\n`, or 0.
    func space(_ at: Int) -> Int {
        guard let byte = self[at] else { return 0 }
        if byte == Ascii.backslash { return self[at + 1].map(Bytes.isWritten) ?? false ? 2 : 0 }
        return plainSpace(at)
    }

    /// The size of the space there, in any script, or 0: the ones of the `\s` of JavaScript, which the contract is in.
    func plainSpace(_ at: Int) -> Int {
        guard let byte = self[at] else { return 0 }
        if byte < 0x80 { return byte == Ascii.space || 0x09...0x0D ~= byte ? 1 : 0 }
        guard let next = self[at + 1] else { return 0 }
        if byte == 0xC2 { return next == 0xA0 ? 2 : 0 }
        guard Bytes.wideSpace.has[Int(byte)], let last = self[at + 2] else { return 0 }
        switch (byte, next) {
        case (0xE1, 0x9A), (0xE3, 0x80): return last == 0x80 ? 3 : 0
        case (0xE2, 0x80): return 0x80...0x8A ~= last || last == 0xA8 || last == 0xA9 || last == 0xAF ? 3 : 0
        case (0xE2, 0x81): return last == 0x9F ? 3 : 0
        case (0xEF, 0xBB): return last == 0xBF ? 3 : 0
        default: return 0
        }
    }

    func spaceSize(before at: Int) -> Int {
        guard let byte = self[at - 1] else { return 0 }
        if self[at - 2] == Ascii.backslash, Bytes.isWritten(byte) { return 2 }
        if byte < 0x80 { return plainSpace(at - 1) }
        return [2, 3].first { plainSpace(at - $0) == $0 } ?? 0
    }

    private static let wideSpace = ByteSet(starting: ByteSet.wideSpace)

    private static func isWritten(_ byte: UInt8) -> Bool { byte == 0x6E || byte == 0x72 || byte == 0x74 }

    /// Whether the word, in small letters, is there in any case.
    func hasWord(_ word: [UInt8], at: Int) -> Bool {
        guard at >= 0, at + word.count <= count else { return false }
        for (i, byte) in word.enumerated() where bytes[at + i] | 0x20 != byte { return false }
        return true
    }

    /// That many characters before, or the start of the text.
    func back(from: Int, _ characters: Int) -> Int {
        var at = from
        var left = characters
        while at > 0, left > 0 {
            at -= 1
            if bytes[at] & 0xC0 != 0x80 { left -= 1 }
        }
        return at
    }
}
