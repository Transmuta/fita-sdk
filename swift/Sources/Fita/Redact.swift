import Foundation

/// What to hide besides what never leaves the app (the `redact` option of `Fita.start`).
///
/// Two layers: password, secret, token, API key, private key, credential, `authorization`, cookie and CSRF, anywhere
/// in the field name; and CPF, CNPJ, card and CVV, as a whole word of the name (`card_number`, and not `discard`) and
/// by the format in any text (a card that passes Luhn, a CPF and a CNPJ with the right check digits). What cannot be
/// a secret stays: `true`, `false` and a count of tokens (`prompt_tokens: 812`). `allow` releases any exact name, and
/// `patterns: false` turns off the search by format; `Bearer …`, a JWT, the password in a connection address and the
/// values of the row a database quotes in its error never go out.
public struct FitaRedact: Sendable {
    /// Extra fields to hide: the name contains the text, ignoring case, `-` and `_`.
    public var fields: [String]
    /// Extra fields to hide, by a regular expression on the name.
    public var expressions: [String]
    /// Exact names that may pass, credentials included: the value goes out in the clear, and the SDK warns.
    public var allow: [String]
    /// Looks for CPF, CNPJ and cards in any text. On by default.
    public var patterns: Bool

    /// Without any argument, only the default.
    public init(fields: [String] = [], expressions: [String] = [], allow: [String] = [], patterns: Bool = true) {
        self.fields = fields
        self.expressions = expressions
        self.allow = allow
        self.patterns = patterns
    }
}

/// The redaction of what leaves the app, the same in every Fita SDK (`contract/redact.json`).
struct Redact: Sendable {
    static let redacted = "[redacted]"
    static let maxString = 32 * 1024
    static let maxDepth = 10
    static let maxKeys = 200
    static let maxItems = 100

    /// The names of credentials, which count anywhere in the field name (`accesstoken`).
    private static let credentials = [
        "senha", "password", "passwd", "secret", "token", "apikey", "privatekey", "credential",
        "authorization", "cookie", "csrf", "xsrf",
    ].map(Word.init)
    /// The names of personal data, which count as a whole word of the field name. The last three are the ones people
    /// write together.
    private static let personal: Set<String> = Set(
        ["cartao", "card", "cvv", "cpf", "cnpj", "creditcard", "debitcard", "cardnumber"].flatMap { [$0, $0 + "s"] } + ["cartoes"])

    /// The size of the shortest name in the lists: `cpf`.
    private static let shortestName = 3

    /// What every one of them has: the names without any of these need no splitting into words.
    private static let personalStems = ["cartao", "cartoes", "card", "cvv", "cpf", "cnpj"].map(Word.init)

    let patterns: Bool
    let expressions: Expressions
    /// The names in `allow` that are a credential's: the app chose to send them, and the SDK warns.
    let released: [String]
    private let added: [Word]
    private let allowed: Set<String>

    init(_ options: FitaRedact = FitaRedact()) {
        patterns = options.patterns
        added = options.fields.map(Redact.normalize).filter { !$0.isEmpty }.map(Word.init)
        expressions = Expressions(options.expressions)
        var allowed = Set<String>()
        var released: [String] = []
        for name in options.allow {
            let n = Redact.normalize(name)
            if n.isEmpty { continue }
            allowed.insert(n)
            if Redact.isCredential(n) { released.append(name) }
        }
        self.allowed = allowed
        self.released = released
    }

    /// The name without case and only with letters and digits (`X-Api-Key` becomes `xapikey`).
    static func normalize(_ name: String) -> String {
        // almost every name is ASCII, and this runs for each field of each log
        if name.utf8.allSatisfy({ $0 < 0x80 }) {
            let kept = name.utf8.lazy.filter { Ascii.isSmall($0) || Ascii.isCapital($0) || Ascii.isDigit($0) }
            return String(decoding: kept.map { Ascii.isCapital($0) ? $0 | 0x20 : $0 }, as: UTF8.self)
        }
        return String(
            String.UnicodeScalarView(
                name.lowercased().unicodeScalars.filter {
                    ("a"..."z").contains($0) || ("0"..."9").contains($0)
                }))
    }

    private static func isCredential(_ normalized: String) -> Bool {
        credentials.contains { $0.isIn(normalized) }
    }

    private static func isPersonal(_ name: String, _ normalized: String) -> Bool {
        // splitting into words costs, and almost no name gets this far
        guard personalStems.contains(where: { $0.isIn(normalized) }) else { return false }
        return words(name).contains(where: personal.contains)
    }

    /// The words of a name, in lowercase: `cardNumber`, `CPFCliente` and `user.card_2` have `card`, `cpf` and `card`.
    private static func words(_ name: String) -> [String] {
        let bytes = Array(name.utf8)
        var words: [String] = []
        var word: [UInt8] = []
        for (i, byte) in bytes.enumerated() {
            let capital = Ascii.isCapital(byte)
            // a capital starts a word after a small letter, and closes an acronym before one
            let starts = capital && i > 0 && (Ascii.isSmall(bytes[i - 1]) || (i + 1 < bytes.count && Ascii.isSmall(bytes[i + 1])))
            if starts || !(capital || Ascii.isSmall(byte)), !word.isEmpty {
                words.append(String(decoding: word, as: UTF8.self))
                word = []
            }
            if capital || Ascii.isSmall(byte) { word.append(byte | 0x20) }
        }
        if !word.isEmpty { words.append(String(decoding: word, as: UTF8.self)) }
        return words
    }

    /// Whether the value cannot be a secret: `hasPassword: true`, and a count, which is a number under `tokens`, in the
    /// plural, with nothing else of a credential in the name. Any other number may be one (`reset_token: 482913`).
    private static func isHarmless(_ name: String, _ value: JSON?, _ isSecret: (String) -> Bool) -> Bool {
        guard let value else { return false }
        if case .bool = value { return true }
        guard value.number != nil else { return false }
        let all = words(name)
        let rest = all.filter { $0 != "tokens" }
        return rest.count < all.count && !isSecret(rest.joined())
    }

    /// What the app chose, which comes first: the name it lets through, and the one it hides whatever the value.
    private func chosen(_ name: String, _ normalized: String) -> Bool? {
        if allowed.contains(normalized) { return false }
        if added.contains(where: { $0.isIn(normalized) }) { return true }
        return expressions.match(name) ? true : nil
    }

    /// Whether a name this short (`id`, `7`) is never a secret's, without reading it: a text may have thousands of them.
    func isTooShort(_ bytes: Int) -> Bool { bytes < Redact.shortestName && added.isEmpty && expressions.isEmpty }

    /// Whether the value is hidden by the field name. Without the value, or with a text, the name alone decides.
    func isSecretName(_ name: String, _ value: JSON? = nil) -> Bool {
        let n = Redact.normalize(name)
        if let chosen = chosen(name, n) { return chosen }
        guard Redact.isCredential(n) || Redact.isPersonal(name, n) else { return false }
        return !Redact.isHarmless(name, value, Redact.isCredential)
    }

    /// The same for a parameter in a text (`?code=…`), whose list of names is longer.
    private func isSecretParam(_ name: String, _ value: String) -> Bool {
        guard Redact.hasSecretWord(name) else { return false }
        if let chosen = chosen(name, Redact.normalize(name)) { return chosen }
        return !Redact.isHarmless(name, ObjectText.bareValue(value), Redact.hasSecretWord)
    }

    private static func hasSecretWord(_ name: String) -> Bool {
        let name = name.lowercased()
        return secretWords.contains { $0.isIn(name) }
    }

    // MARK: - The text

    /// An expression written in here. The `try!` does not fail: all of them are built in the first test.
    private static func compile(_ pattern: String) -> NSRegularExpression {
        // swift-format-ignore: NeverUseForceTry
        try! NSRegularExpression(pattern: pattern)
    }

    // Runs of 11 to 19 digits, with a dot, hyphen, slash or space between them, that touch neither an ASCII letter
    // nor a digit on either side: the release's SHA, a UUID and a hexadecimal id are not documents. `[0-9]`, not
    // `\d`, which in ICU matches digits of any script.
    private static let digitRun = compile(
        "(^|[^0-9A-Za-z])([0-9](?:[ ./-]?[0-9]){10,18})(?![0-9A-Za-z])"
    )
    /// The spaces, for the contract's expressions: the ones of the `\s` of JavaScript. ICU's leaves `\u{FEFF}` out and has
    /// `\u{85}`, and Foundation's has `\u{200B}` too: a value that ended there would go out from it on.
    private static let space =
        "\t\n\u{0B}\u{0C}\r \u{A0}\u{1680}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}"
        + String(String.UnicodeScalarView((0x2000...0x200A).compactMap(Unicode.Scalar.init)))
    // The parameter of an address: after ?, &, ; or a space, or at the start of the text. The expression matches only
    // the name and the equals sign, and the secret word is looked up in the name, in `hideParams`. With the word
    // inside it, an address with "key" repeated and without the equals sign made the search backtrack at every
    // letter: 33 KB stopped the app for seconds.
    private static let param = compile("(?:^|[?&;\u{85}\(space)])([A-Za-z0-9_-]*)=")
    private static let secretWords = [
        "token", "key", "senha", "secret", "password", "passwd", "code", "signature", "sig", "auth",
    ].map(Word.init)
    // The value that has already been redacted as an object's field: it is in quotes, or it is a whole [redacted].
    // Without this, `{id=7, senha=x, nome=Ana}` would lose the comma.
    private static let alreadyHidden = compile("\\\\*[\"']|\\[redacted\\](?=[,}\\])\"'&#\(space)]|$)")
    private static let hiddenStart = Array("\\\"'[".utf16)
    private static let valueEnd = CharacterSet(charactersIn: "&#\"'" + space)
    // `Bearer <token>`: 8 characters of token or more. What is only letters, and short, is a word ("Bearer
    // authentication failed"), and stays.
    private static let bearer = compile(
        "(?:^|[^A-Za-z0-9])[Bb][Ee][Aa][Rr][Ee][Rr][ \\t]+([A-Za-z0-9._~+/=-]{8,})"
    )
    private static let word = compile("^[A-Za-z]{1,19}\\.?$")
    // A bare JWT. What comes before it cannot be from its alphabet: without that, "eyJ" repeated would restart the
    // search every three letters.
    private static let jwt = compile(
        "(?:^|[^A-Za-z0-9_-])(eyJ[A-Za-z0-9_-]+\\.eyJ[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]*)"
    )

    /// The text without what a driver writes (`DriverText`, always) and without credentials (`Bearer` and a JWT, always;
    /// the field of an object written in the text and the parameter with a secret's name), and without cards, CPF and
    /// CNPJ when `patterns` is on. The order matters: a document replaced in the middle of a JWT would break it apart,
    /// and in `authorization:Bearer abc` the field and the parameter only go up to the space.
    func text(_ value: String) -> String {
        var out = value
        if out.utf8.count > Redact.maxString, out.unicodeScalars.count > Redact.maxString {
            out = String(String.UnicodeScalarView(out.unicodeScalars.prefix(Redact.maxString))) + "…"
        }
        // hiding adds none of what the others look for, so one reading serves them all
        let has = Clues(out)
        if has.driver { out = DriverText.hide(out) ?? out }
        if has.bearer {
            out = Redact.replace(Redact.bearer, in: out) { token in
                let whole = NSRange(location: 0, length: (token as NSString).length)
                return Redact.word.firstMatch(in: token, range: whole) == nil
            }
        }
        if has.jwt { out = Redact.replace(Redact.jwt, in: out) { _ in true } }
        if has.colon || has.equals { out = ObjectText.hide(out, self) }
        if patterns, has.digits >= Redact.minDocument { out = Redact.replace(Redact.digitRun, in: out, where: Redact.isDocument) }
        return has.equals ? hideParams(out) : out
    }

    /// The digits of the shortest document, a CPF.
    private static let minDocument = 11

    /// What each expression needs to find anything, read in one pass: almost no text has any of it, and an expression
    /// costs much more than looking at the bytes.
    private struct Clues {
        private static let bearerWord = Word("bearer")
        private static let jwtStart = Word("eyJ")
        private static let address = Word("://")
        private static let inSql = Word("SQL ")
        private static let dash = Word("- ")

        var digits = 0
        var colon = false
        var equals = false
        var bearer = false
        var jwt = false
        /// What an address, a statement or a sentence of a database has: `://`, a colon and a space, ` - `, a quote, a line
        /// break (`\\n` too) or what opens a value. One of Java's has none of them.
        var driver = false

        init(_ text: String) {
            var text = text
            text.withUTF8 { bytes in
                for (i, byte) in bytes.enumerated() {
                    switch byte {
                    case 0x30...0x39: digits += 1
                    case Ascii.colon:
                        colon = true
                        driver = driver || (i + 1 < bytes.count && bytes[i + 1] == Ascii.space) || Clues.address.starts(bytes, at: i)
                    case Ascii.quote, Ascii.apostrophe, Ascii.newline, Ascii.backslash, Ascii.openParen, Ascii.openBrace,
                        Ascii.openBracket, Ascii.backtick, Ascii.dollar:
                        driver = true
                    // ` - `, which may come after a statement with none of them
                    case Ascii.hyphen: driver = driver || Clues.dash.starts(bytes, at: i)
                    case Ascii.equals: equals = true
                    case 0x42, 0x62:
                        bearer = bearer || Clues.bearerWord.starts(bytes, at: i, mask: 0x20)
                    case 0x53: driver = driver || Clues.inSql.starts(bytes, at: i)
                    case 0x65: jwt = jwt || Clues.jwtStart.starts(bytes, at: i)
                    default: break
                    }
                }
            }
        }
    }

    /// The text with the last group of each match replaced by `[redacted]`, when `secret` says so.
    private static func replace(_ regex: NSRegularExpression, in text: String, where secret: (String) -> Bool) -> String {
        let source = text as NSString
        let found = regex.matches(in: text, range: NSRange(location: 0, length: source.length))
            .map { $0.range(at: regex.numberOfCaptureGroups) }
            .filter { secret(source.substring(with: $0)) }
        return hide(found, in: source) ?? text
    }

    private static func hide(_ ranges: [NSRange], in source: NSString) -> String? {
        guard !ranges.isEmpty else { return nil }
        var out = ""
        var last = 0
        for range in ranges {
            out += source.substring(with: NSRange(location: last, length: range.location - last))
            out += redacted
            last = range.location + range.length
        }
        return out + source.substring(from: last)
    }

    /// The text with the value of each parameter with a secret's name hidden.
    private func hideParams(_ text: String) -> String {
        let source = text as NSString
        var found: [NSRange] = []
        var end = 0
        for match in Redact.param.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            // what is inside a secret's value has already gone with it
            guard match.range.location >= end else { continue }
            let name = source.substring(with: match.range(at: 1))
            guard Redact.hasSecretWord(name) else { continue }
            let start = match.range.location + match.range.length
            let rest = NSRange(location: start, length: source.length - start)
            // each match reads the whole text again: only where one can start
            if rest.length > 0, Redact.hiddenStart.contains(source.character(at: start)),
                Redact.alreadyHidden.firstMatch(in: text, options: .anchored, range: rest) != nil
            {
                continue
            }
            let next = source.rangeOfCharacter(from: Redact.valueEnd, options: [], range: rest)
            let stop = next.location == NSNotFound ? source.length : next.location
            guard isSecretParam(name, source.substring(with: NSRange(location: start, length: stop - start))) else { continue }
            end = stop
            found.append(NSRange(location: start, length: end - start))
        }
        return Redact.hide(found, in: source) ?? text
    }

    private static func isDocument(_ run: String) -> Bool {
        let digits = run.filter { $0.isASCII && $0.isNumber }
        return (digits.count == 11 && cpfOk(digits))
            || (digits.count == 14 && cnpjOk(digits))
            || ((13...19).contains(digits.count) && !allSame(digits) && luhn(digits))
    }

    private static func values(_ digits: String) -> [Int] {
        digits.unicodeScalars.map { Int($0.value) - 48 }
    }

    private static func allSame(_ digits: String) -> Bool {
        Set(digits).count == 1
    }

    static func luhn(_ digits: String) -> Bool {
        var sum = 0
        for (index, digit) in values(digits).reversed().enumerated() {
            var d = digit
            if index % 2 == 1 {
                d *= 2
                if d > 9 { d -= 9 }
            }
            sum += d
        }
        return sum % 10 == 0
    }

    static func cpfOk(_ digits: String) -> Bool {
        let d = values(digits)
        guard d.count == 11, !allSame(digits) else { return false }
        func check(_ length: Int) -> Bool {
            var sum = 0
            for i in 0..<length { sum += d[i] * (length + 1 - i) }
            let rest = (sum * 10) % 11
            return (rest == 10 ? 0 : rest) == d[length]
        }
        return check(9) && check(10)
    }

    static func cnpjOk(_ digits: String) -> Bool {
        let d = values(digits)
        guard d.count == 14, !allSame(digits) else { return false }
        func check(_ length: Int) -> Bool {
            let weights = length == 12 ? [5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2] : [6, 5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2]
            var sum = 0
            for i in 0..<length { sum += d[i] * weights[i] }
            let rest = sum % 11
            return (rest < 2 ? 0 : 11 - rest) == d[length]
        }
        return check(12) && check(13)
    }

    // MARK: - The whole data

    /// A copy of the value already without what cannot go out, within the size caps.
    func clean(_ value: JSON) -> JSON {
        walk(value, depth: 0)
    }

    private func walk(_ value: JSON, depth: Int) -> JSON {
        switch value {
        case .null, .bool, .int: return value
        case .double(let number):
            if number.isFinite { return value }
            return .string(number.isNaN ? "NaN" : (number > 0 ? "Infinity" : "-Infinity"))
        case .string(let text): return .string(self.text(text))
        case .array(let items):
            if depth >= Redact.maxDepth { return .string("[…]") }
            return .array(items.prefix(Redact.maxItems).map { walk($0, depth: depth + 1) })
        case .object(let members):
            if depth >= Redact.maxDepth { return .string("[…]") }
            return object(members.prefix(Redact.maxKeys), depth: depth)
        }
    }

    private func object(_ members: some Sequence<(String, JSON)>, depth: Int) -> JSON {
        .object(
            members.map { key, item in
                // the name is the app's text as much as the value
                (text(key), isSecretName(key, item) ? .string(Redact.redacted) : walk(item, depth: depth + 1))
            })
    }

    private static let logFields: Set<String> = [
        "dt", "level", "message", "service", "env", "release", "user_id", "trace_id", "span_id", "logger", "screen",
    ]

    /// Whether it is one of the fields the SDK itself puts in a log. They are left out of the cap on fields, which is
    /// for the app's fields: counted together, a log with 200 fields lost its own message.
    static func isLogField(_ name: String) -> Bool {
        logFields.contains(name) || name.hasPrefix("flag.")
    }

    private func cleanLog(_ data: JSON) -> JSON {
        guard case .object(let members) = data else { return clean(data) }
        var count = 0
        let kept = members.filter { name, _ in
            if Redact.isLogField(name) { return true }
            count += 1
            return count <= Redact.maxKeys
        }
        return object(kept, depth: 0)
    }

    // The ids the SDK itself puts in (the trace's and the error event's) pass untouched, if they have the exact
    // shape of an id. With another shape, redaction applies as always.
    private static let ids: [String: [([String], Int)]] = [
        "log": [(["trace_id"], 32), (["span_id"], 16)],
        "error": [(["event_id"], 32), (["contexts", "trace", "trace_id"], 32), (["contexts", "trace", "span_id"], 16)],
    ]

    private static func isId(_ text: String, length: Int) -> Bool {
        text.utf8.count == length && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// The data of an item (`log`, `error`, `event`) redacted, with the SDK's ids untouched.
    func cleanItem(type: String, _ data: JSON) -> JSON {
        var out = type == "log" ? cleanLog(data) : clean(data)
        for (path, length) in Redact.ids[type] ?? [] {
            guard let original = Redact.dig(data, path)?.string, Redact.isId(original, length: length) else { continue }
            out = Redact.put(out, path, .string(original))
        }
        return type == "error" ? Redact.keepImageIds(data, out) : out
    }

    // The UUID of each image (`debug_meta.images`) also passes: with many digits in a row it looks like a card, and
    // without it the stack cannot be translated in any error of that build.
    private static func keepImageIds(_ data: JSON, _ clean: JSON) -> JSON {
        let path = ["debug_meta", "images"]
        guard let from = dig(data, path)?.array, let to = dig(clean, path)?.array else { return clean }
        let images = zip(from, to).map { original, image -> JSON in
            guard let id = original["debug_id"]?.string, UUID(uuidString: id) != nil, image["debug_id"] != nil else { return image }
            return image.setting("debug_id", .string(id))
        }
        return put(clean, path, .array(images))
    }

    private static func dig(_ value: JSON, _ path: [String]) -> JSON? {
        var node: JSON? = value
        for key in path { node = node?[key] }
        return node
    }

    private static func put(_ value: JSON, _ path: [String], _ item: JSON) -> JSON {
        guard let key = path.first, let current = value[key] else { return value }
        return value.setting(key, path.count == 1 ? item : put(current, Array(path.dropFirst()), item))
    }
}

/// A piece of text to look for inside others, as bytes: `String.contains` costs ten times as much, and this runs for
/// each field of each log.
struct Word: Sendable {
    private let bytes: [UInt8]

    init(_ text: String) { bytes = Array(text.utf8) }

    func isIn(_ text: String) -> Bool {
        var text = text
        return text.withUTF8 { all in
            all.count >= bytes.count && (0...(all.count - bytes.count)).contains { starts(all, at: $0) }
        }
    }

    /// Whether it is at that place. `mask` is set on each byte before comparing: `0x20` makes a letter lowercase.
    func starts(_ all: UnsafeBufferPointer<UInt8>, at place: Int, mask: UInt8 = 0) -> Bool {
        guard place + bytes.count <= all.count else { return false }
        for i in bytes.indices where all[place + i] | mask != bytes[i] { return false }
        return true
    }
}
