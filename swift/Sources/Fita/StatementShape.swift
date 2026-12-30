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
    /// The first table, and what is before its name.
    private var firstTable = (from: 0, at: -1, quote: nil as UInt8?)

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
        case 0x72: return word(.replace, at).map { afterReplace($0).contains(where: isInto) } ?? false
        case 0x6D: return word(.merge, at).flatMap { word(.into, spaced($0)) }.map { hasTable($0, then: [.using]) } ?? false
        case 0x75: return word(.update, at).map { isUpdate($0) } ?? false
        case 0x64:
            return word(.delete, at).map { end in
                afterDelete(end).contains { hasTable($0, then: [.where, .using, .order, .limit, .returning]) }
            } ?? word(.do, at).map(isDo) ?? false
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
        static let `do` = Keyword("do")
        static let `in` = Keyword("in")
        static let like = Keyword("like")
        static let ilike = Keyword("ilike")
        static let between = Keyword("between")
        static let `is` = Keyword("is")
        static let null = Keyword("null")
        static let join = Keyword("join")
        static let on = Keyword("on")
        static let group = Keyword("group")
        static let by = Keyword("by")
        static let offset = Keyword("offset")
        static let beforeTable = ["from", "into", "update", "join", "table"].map(Keyword.init)
        static let beforeUpdated = ["low_priority", "ignore", "only"].map(Keyword.init)
        static let beforeReplaced = ["low_priority", "delayed"].map(Keyword.init)
        static let beforeDeleted = ["low_priority", "quick", "ignore"].map(Keyword.init)
        static let conflicts = ["abort", "fail", "ignore", "replace", "rollback"].map(Keyword.init)
        static let or = Keyword("or")
        static let only = Keyword("only")
        static let joins = ["left", "right", "full", "inner", "outer", "cross", "natural"].map(Keyword.init)
        static let functions = ["cast(", "convert(", "sleep(", "get_lock(", "release_lock("].map(Keyword.init)
        static let json = Keyword("json_")
    }

    // MARK: - The words before the table

    /// What MySQL, SQLite and Postgres take between the first word and the table, `update or ignore t`: after each of
    /// the words that are there, from none to `most`. A table may have the name of one of them.
    private func past(_ end: Int, _ words: [Keyword], most: Int, conflict: Bool = false) -> [Int] {
        var ends = [end]
        while ends.count <= most, let at = spaced(ends[ends.count - 1]) {
            let or = conflict ? word(.or, at).flatMap { spaced($0) } : nil
            guard let next = wordEnd(words, at) ?? or.flatMap({ wordEnd(Keyword.conflicts, $0) }) else { break }
            ends.append(next)
        }
        return ends
    }

    private func afterUpdate(_ end: Int) -> [Int] { past(end, Keyword.beforeUpdated, most: 2, conflict: true) }
    private func afterReplace(_ end: Int) -> [Int] { past(end, Keyword.beforeReplaced, most: 1) }

    /// After the `from`, and the `only` after it.
    private func afterDelete(_ end: Int) -> [Int] {
        let from = past(end, Keyword.beforeDeleted, most: 3).compactMap { word(.from, spaced($0)) }
        return from + from.compactMap { word(.only, spaced($0)) }
    }

    /// The end of the one of the words that is there, whole.
    private func wordEnd(_ words: [Keyword], _ at: Int) -> Int? {
        words.first { hasWhole([$0], at) }.map { at + $0.bytes.count }
    }

    /// The text with `x` in the place of the first word of a `merge` and of the statements with more words than the plain
    /// ones, or `nil` when it has none.
    static func blankWords(_ text: Bytes) -> Bytes? {
        let shape = StatementShape(text)
        var blank: [UInt8]?
        var next = 0
        while case let at = StatementText.FirstWord.next(text, from: next), at < text.count {
            next = at + 1
            guard text.startsWord(at), let word = shape.wordWithMore(at) else { continue }
            var bytes = blank ?? text.bytes
            // the only copy: with two of them, each word would copy the text again
            blank = nil
            for i in at..<(at + word.bytes.count) { bytes[i] = 0x78 }
            blank = bytes
        }
        return blank.map { Bytes($0) }
    }

    private func wordWithMore(_ at: Int) -> Keyword? {
        let words: [Keyword] = [.merge, .update, .delete, .replace, .insert]
        guard let first = words.first(where: { word($0, at) != nil }) else { return nil }
        let end = at + first.bytes.count
        guard let next = spaced(end) else { return nil }
        switch text.bytes[at] | 0x20 {
        case 0x6D: return hasWhole([.into], next) ? first : nil
        case 0x75: return hasWhole([.or] + Keyword.beforeUpdated, next) || hasJoin(end) ? first : nil
        case 0x64:
            let isOnly = word(.from, next).flatMap(spaced).map { hasWhole([.only], $0) } ?? false
            return isOnly || hasWhole(Keyword.beforeDeleted, next) ? first : nil
        case 0x72: return hasWhole(Keyword.beforeReplaced, next) ? first : nil
        default: return isInsert(end, isIntoAs) ? first : nil
        }
    }

    /// A `join` near, on the same line.
    private func hasJoin(_ end: Int) -> Bool {
        let from = gaps(end)
        guard let first = from.first, let last = from.last else { return false }
        let far = min(text.forward(from: last, StatementShape.far) + 1, text.count)
        var at = first
        while case let next = text.first(of: StatementShape.initialJ, from: at + 1, to: far), next < far {
            if text.startsWord(next), hasWhole([.join], next), isNear(from, next) == true { return true }
            at = next
        }
        return false
    }

    /// `into users as`
    private func isIntoAs(_ end: Int) -> Bool {
        guard let into = word(.into, spaced(end)) else { return false }
        return gaps(into).contains { from in
            var at = from
            var characters = 0
            while at < text.count, characters <= StatementShape.far {
                if at > from, let next = spaced(at), hasWhole([.as], next) { return true }
                if text.plainSpace(at) > 0 { return false }
                if text.bytes[at] & 0xC0 != 0x80 { characters += 1 }
                at += 1
            }
            return false
        }
    }

    // MARK: - Each one

    /// `insert or ignore into users (…`
    private func isInsert(_ end: Int) -> Bool { isInsert(end, isInto) }

    private func isInsert(_ end: Int, _ isInto: (Int) -> Bool) -> Bool {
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
    private func hasTable(_ from: Int, then words: [Keyword]) -> Bool { hasTable(from) { hasWhole(words, $0) } }

    private func hasTable(_ from: Int, then isNext: (Int) -> Bool) -> Bool {
        tableEnds(from).contains { end in
            guard let at = spaced(end) else { return false }
            if isNext(at) { return true }
            let names = [at, word(.as, at).flatMap(spaced)].compactMap { $0 }
            return names.contains { aliasEnd($0).flatMap(spaced).map(isNext) ?? false }
        }
    }

    /// The end of the other name a statement gives to a table, which may be between quotes.
    private func aliasEnd(_ from: Int) -> Int? {
        guard let first = text[from] else { return nil }
        let close = first == Ascii.openBracket ? Ascii.closeBracket : first
        guard close != first || first == Ascii.quote || first == Ascii.backtick else {
            let end = text.skip(StatementShape.name, from: from)
            return 1...60 ~= end - from ? end : nil
        }
        guard let end = text.find([close], from: from + 1, to: min(from + 242, text.count)), 1...60 ~= text.characters(from + 1, end),
            text.find([Ascii.newline], from: from + 1, to: end) == nil
        else { return nil }
        return end + 1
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
    private func isWith(_ end: Int) -> Bool { isWith(end, isAs) }

    private func isWith(_ end: Int, _ isAs: (Int) -> Bool) -> Bool {
        let names = [end, word(.recursive, spaced(end))].compactMap { $0 }
        return names.contains { name in
            tableEnds(name).contains { end in
                guard let at = skip(end) else { return false }
                if isAs(at) { return true }
                guard text[at] == Ascii.openParen else { return false }
                let close = text.first(of: StatementShape.parentheses, from: at + 1)
                guard text[close] == Ascii.closeParen, 1...1000 ~= text.characters(at + 1, close) else { return false }
                return skip(close + 1).map(isAs) ?? false
            }
        }
    }

    private func isAs(_ at: Int) -> Bool { afterAs(at) != nil }

    /// The parenthesis after the `as`.
    private func afterAs(_ at: Int) -> Int? {
        guard let end = word(.as, at), let next = skip(end) else { return nil }
        if text[next] == Ascii.openParen { return next }
        let what = word(.not, next).flatMap(spaced) ?? next
        return word(.materialized, what).flatMap { skip($0) }.flatMap { text[$0] == Ascii.openParen ? $0 : nil }
    }

    /// `do sleep(1)`
    private func isDo(_ end: Int) -> Bool {
        guard let at = spaced(end) else { return false }
        if Keyword.functions.contains(where: { word($0, at) != nil }) { return true }
        guard let name = word(.json, at) else { return false }
        let end = text.skip(StatementShape.name, from: name)
        return 1...30 ~= end - name && text[end] == Ascii.openParen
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

    // MARK: - A whole one

    /// Whether what starts there is a statement when nothing else says so. A `select` is told by its table.
    func isWhole(_ at: Int) -> Bool {
        switch text.bytes[at] | 0x20 {
        case 0x69: return word(.insert, at).map { isInsert($0, isIntoWhole) } ?? false
        case 0x72: return word(.replace, at).map { afterReplace($0).contains(where: isIntoWhole) } ?? false
        case 0x75: return word(.update, at).map { afterUpdate($0).contains { hasTable($0, then: isUpdated) } } ?? false
        case 0x6D: return word(.merge, at).flatMap { word(.into, spaced($0)) }.map { hasTable($0, then: isMerged) } ?? false
        case 0x64:
            return word(.delete, at).map { end in
                afterDelete(end).contains { hasTable($0) { isCondition($0) || hasWhole([.using], $0) } }
            } ?? word(.do, at).map(isDo) ?? false
        case 0x77:
            return word(.with, at).map { end in
                isWith(end) { at in
                    afterAs(at).flatMap { skip($0 + 1) }.map { hasWhole([.select, .insert, .update, .delete, .values], $0) } ?? false
                }
            } ?? false
        default: return false
        }
    }

    /// `set name =`, or a join before it.
    private func isUpdated(_ at: Int) -> Bool {
        if word(.set, at).map(isSet) ?? false { return true }
        return isJoin(at) { end in
            var at = text.first(of: StatementShape.initialS, from: end + 1)
            while at < text.count {
                if setSpace(at) != nil, spaces(before: at).contains(where: { isNear([end], $0) == true }) { return true }
                if isNear([end], at) == nil, at - end > StatementShape.far + 4 * StatementShape.most { return false }
                at = text.first(of: StatementShape.initialS, from: at + 1)
            }
            return false
        }
    }

    /// `using (select`, `using shops s on p.id =`
    private func isMerged(_ at: Int) -> Bool {
        guard let end = word(.using, at) else { return false }
        if let open = skip(end), text[open] == Ascii.openParen {
            return skip(open + 1).map { hasWhole([.select, .values, .with], $0) } ?? false
        }
        return hasTable(end) { at in
            guard hasWhole([.on], at) else { return false }
            let from = at + Keyword.on.bytes.count
            guard let equals = text.find([Ascii.equals], from: from + 1, to: min(from + 4 * StatementShape.far + 2, text.count))
            else { return false }
            return isNear([from], equals) == true
        }
    }

    /// `into users (name) values`, `into users as u (name) values`
    private func isIntoWhole(_ end: Int) -> Bool {
        guard let into = word(.into, spaced(end)) else { return false }
        let next: [Keyword] = [.values, .select, .default, .overriding, .set]
        let ends = tableEnds(into)
        let named = ends.compactMap { end -> Int? in
            guard let name = word(.as, spaced(end)).flatMap({ spaced($0) }) else { return nil }
            let end = text.skip(StatementShape.quotedName, from: name)
            return 1...60 ~= end - name ? end : nil
        }
        return (ends + named).contains { end in
            guard let at = skip(end) else { return false }
            if hasWhole(next, at) { return true }
            guard text[at] == Ascii.openParen else { return false }
            let close = text.first(of: StatementShape.parentheses, from: at + 1)
            guard text[close] == Ascii.closeParen, 1...2000 ~= text.characters(at + 1, close) else { return false }
            return skip(close + 1).map { hasWhole(next, $0) } ?? false
        }
    }

    /// The next ` from ` from there on, or the end of the text.
    func table(after start: Int) -> Int {
        var at = text.first(of: StatementShape.initialF, from: start)
        while at < text.count {
            if text.spaceSize(before: at) > 0, let end = word(.from, at), text.space(end) > 0 { return at }
            at = text.first(of: StatementShape.initialF, from: at + 1)
        }
        return at
    }

    /// Where the first table comes from there on, and what is before its name: a quote (`` ` ``, `"`), or something else.
    /// Some libraries write a text between double quotes, and the quotes of their names say so.
    mutating func table(from start: Int) -> (at: Int, quote: UInt8?) {
        if firstTable.from <= start, firstTable.at >= start { return (firstTable.at, firstTable.quote) }
        var at = text.first(of: StatementShape.initialTable, from: start)
        var quote: UInt8?
        while at < text.count {
            if text.startsWord(at), let name = Keyword.beforeTable.compactMap({ spaced(word($0, at)) }).first {
                // update ignore `users`
                let updated = word(.update, at).flatMap { spaced(afterUpdate($0).last) }.flatMap(quoted)
                quote = updated == Ascii.backtick ? updated : quoted(name)
                break
            }
            at = text.first(of: StatementShape.initialTable, from: at + 1)
        }
        firstTable = (start, at, quote)
        return (at, quote)
    }

    /// What the name starts with, whose quote may be written out.
    private func quoted(_ name: Int) -> UInt8? { text[name] == Ascii.backslash ? text[name + 1] : text[name] }

    /// Whether the table of a `select` has after it what a statement does, and not a sentence ("select a plan from the
    /// list").
    func isSelectWhole(from at: Int) -> Bool {
        guard let end = word(.from, at) else { return false }
        if hasValues(end) { return true }
        return hasTable(end) { at in
            if isCondition(at) || isJoin(at) { return true }
            if let end = word(.order, at) ?? word(.group, at), let next = spaced(end) { return hasWhole([.by], next) }
            guard let end = word(.limit, at) ?? word(.offset, at), let next = spaced(end).flatMap({ text[$0] }) else { return false }
            return StatementShape.afterLimit.has[Int(next)]
        }
    }

    /// `people p, (values (1), (2))`
    private func hasValues(_ from: Int) -> Bool {
        tableEnds(from).contains { end in
            let names = spaced(end).map { [$0, word(.as, $0).flatMap(spaced)].compactMap { $0 } } ?? []
            return ([end, end - 1] + names.compactMap(aliasEnd)).contains { at in
                guard text[at] == Ascii.comma, let open = skip(at + 1), text[open] == Ascii.openParen else { return false }
                return word(.values, skip(open + 1)).flatMap(skip).map { text[$0] == Ascii.openParen } ?? false
            }
        }
    }

    /// `inner join orders o on`, and what comes after it.
    private func isJoin(_ start: Int, then isNext: (Int) -> Bool = { _ in true }) -> Bool {
        var at = start
        for _ in 0..<3 {
            guard let next = Keyword.joins.lazy.compactMap({ word($0, at) }).first.flatMap(spaced) else { break }
            at = next
        }
        return word(.join, at).map { hasTable($0) { wordEnd([.on, .using], $0).map(isNext) ?? false } } ?? false
    }

    /// `where id = 1`: what compares is near, and on the same line.
    private func isCondition(_ at: Int) -> Bool {
        guard let end = word(.where, at), var at = gaps(end).last else { return false }
        var characters = 0
        while characters <= StatementShape.far, let byte = text[at] {
            if StatementShape.compares.has[Int(byte)] || (text.startsWord(at) && isComparison(at)) { return true }
            if byte == Ascii.newline { return false }
            if byte & 0xC0 != 0x80 { characters += 1 }
            at += 1
        }
        return false
    }

    /// `in (`, `like`, `between`, `is not null`
    private func isComparison(_ at: Int) -> Bool {
        guard StatementShape.initialCompare.has[Int(text.bytes[at])] else { return false }
        if hasWhole([.like, .ilike, .between], at) { return true }
        if let next = word(.in, at).flatMap(skip) { return text[next] == Ascii.openParen }
        guard let next = word(.is, at).flatMap(spaced) else { return false }
        return hasWhole([.null], word(.not, next).flatMap(spaced) ?? next)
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
        return isSet(end) ? at : nil
    }

    /// `set name =`, from after the `set`.
    private func isSet(_ end: Int) -> Bool {
        gaps(end).contains { name in
            let end = text.firstOrSpace(of: StatementShape.nameEnd, from: name)
            return end > name && text.characters(name, end) <= StatementShape.far && (skip(end).map { text[$0] == Ascii.equals } ?? false)
        }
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
    private func spaced(_ at: Int?) -> Int? { at.flatMap { text.space($0) > 0 ? skip($0) : nil } }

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
                guard let end = text.find([close], from: at + 1, to: min(at + 402, text.count)), 1...100 ~= text.characters(at + 1, end),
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

    private static let most = 20
    private static let far = 300
    private static let alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_"
    private static let name = ByteSet(alphabet + "0123456789")
    private static let quotedName = ByteSet(alphabet + "0123456789\"")
    private static let dotted = ByteSet(alphabet + "0123456789.")
    private static let nameEnd = ByteSet(ByteSet.space + "=", starting: ByteSet.wideSpace)
    private static let parentheses = ByteSet("()")
    /// What a table starts with.
    private static let table = ByteSet(alphabet + "\"`[(\\", notASCII: true)
    /// What a literal starts with.
    private static let opens = ByteSet("'\"$")
    private static let operators = ByteSet("+*/%-")
    private static let afterName = ByteSet(",(=<>|")
    private static let compares = ByteSet("=<>")
    private static let initialCompare = ByteSet("iIlLbB")
    private static let afterLimit = ByteSet("0123456789$?:@")
    private static let initialTable = ByteSet("fFiIuUjJtT")
    private static let initialF = ByteSet("fF")
    private static let initialS = ByteSet("sS")
    private static let initialJ = ByteSet("jJ")
    private static let initialPassword = ByteSet("pPiI")
}

extension Bytes {
    /// The size of the space there, which may be written out, as `\n`, or 0.
    func space(_ at: Int) -> Int {
        guard let byte = self[at] else { return 0 }
        if byte == Ascii.backslash { return self[at + 1].map(Bytes.isWritten) ?? false ? 2 : 0 }
        return plainSpace(at)
    }

    /// The size of the space there, in any script, or 0: a line break, or one of `spaces`, in `contract/redact.json`.
    func plainSpace(_ at: Int) -> Int { at < 0 ? 0 : Bytes.plainSpace(bytes, at) }

    static func plainSpace(_ bytes: [UInt8], _ at: Int) -> Int {
        guard at < bytes.count else { return 0 }
        let byte = bytes[at]
        if byte < 0x80 { return byte == Ascii.space || 0x09...0x0D ~= byte ? 1 : 0 }
        guard at + 1 < bytes.count else { return 0 }
        let next = bytes[at + 1]
        if byte == 0xC2 { return next == 0xA0 || next == 0x85 ? 2 : 0 }
        guard Bytes.wideSpace.has[Int(byte)], at + 2 < bytes.count else { return 0 }
        let last = bytes[at + 2]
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
        // a `_` is not a capital letter
        for (i, byte) in word.enumerated() where bytes[at + i] | 0x20 != byte && bytes[at + i] != byte { return false }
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
