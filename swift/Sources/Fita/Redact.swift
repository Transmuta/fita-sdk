import Foundation

/// What to hide besides what never leaves the app (the `redact` option of `Fita.start`).
///
/// Two layers, as in Sentry: password, secret, token, API key, private key, credential, `authorization`, cookie
/// and CSRF are **always** hidden, by the field name, and no option releases them. CPF, CNPJ, card and CVV are
/// hidden **by default**, by the name and by the format in any text (a card that passes Luhn, a CPF and a CNPJ
/// with the right check digits); `allow` releases an exact name, and `patterns: false` turns off the search by
/// format.
public struct FitaRedact: Sendable {
    /// Extra fields to hide: the name contains the text, ignoring case, `-` and `_`.
    public var fields: [String]
    /// Extra fields to hide, by a regular expression on the name.
    public var expressions: [String]
    /// Exact names that may pass, among the ones hidden by default. The ones that never go out do not pass.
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
struct Redact: @unchecked Sendable {
    static let redacted = "[redacted]"
    static let maxString = 32 * 1024
    static let maxDepth = 10
    static let maxKeys = 200
    static let maxItems = 100

    /// The names that never go out: no option removes one of them.
    private static let always = [
        "senha", "password", "passwd", "secret", "token", "apikey", "privatekey", "credential",
        "authorization", "cookie", "csrf", "xsrf",
    ]
    /// The names hidden by default, which the app can release with `allow`.
    private static let byDefault = ["cartao", "card", "cvv", "cpf", "cnpj"]

    let patterns: Bool
    /// The names in `allow` that were ignored, because they are among the ones that never go out.
    let refused: [String]
    /// The `redact` expressions that do not compile, and for that reason were left out.
    let invalid: [String]
    private let added: [String]
    private let expressions: [NSRegularExpression]
    private let allowed: Set<String>

    init(_ options: FitaRedact = FitaRedact()) {
        patterns = options.patterns
        added = options.fields.map(Redact.normalize).filter { !$0.isEmpty }
        var compiled: [NSRegularExpression] = []
        var invalid: [String] = []
        for source in options.expressions {
            if let regex = try? NSRegularExpression(pattern: source) {
                compiled.append(regex)
            } else {
                invalid.append(source)
            }
        }
        expressions = compiled
        self.invalid = invalid
        var allowed = Set<String>()
        var refused: [String] = []
        for name in options.allow {
            let n = Redact.normalize(name)
            if n.isEmpty { continue }
            if Redact.isAlways(n) { refused.append(name) } else { allowed.insert(n) }
        }
        self.allowed = allowed
        self.refused = refused
    }

    /// The name without case and only with letters and digits (`X-Api-Key` becomes `xapikey`).
    static func normalize(_ name: String) -> String {
        String(
            String.UnicodeScalarView(
                name.lowercased().unicodeScalars.filter {
                    ("a"..."z").contains($0) || ("0"..."9").contains($0)
                }))
    }

    private static func isAlways(_ normalized: String) -> Bool {
        always.contains { normalized.contains($0) }
    }

    func isSecretName(_ name: String) -> Bool {
        let n = Redact.normalize(name)
        if Redact.isAlways(n) { return true }
        if allowed.contains(n) { return false }
        if Redact.byDefault.contains(where: { n.contains($0) }) || added.contains(where: { n.contains($0) }) { return true }
        let range = NSRange(name.startIndex..., in: name)
        return expressions.contains { $0.firstMatch(in: name, range: range) != nil }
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
    // The parameter of an address: after ?, &, ; or a space, or at the start of the text. The expression matches only
    // the name and the equals sign, and the secret word is looked up in the name, in `hideParams`. With the word
    // inside it, an address with "key" repeated and without the equals sign made the search backtrack at every
    // letter: 33 KB stopped the app for seconds.
    private static let param = compile("(?:^|[?&;\\s])([A-Za-z0-9_-]*)=")
    private static let secretWords = [
        "token", "key", "senha", "secret", "password", "passwd", "code", "signature", "sig", "auth",
    ]
    // The value that has already been redacted as an object's field: it is in quotes, or it is a whole [redacted].
    // Without this, `{id=7, senha=x, nome=Ana}` would lose the comma.
    private static let alreadyHidden = compile("\\\\*[\"']|\\[redacted\\](?=[,}\\])\"'\\s&#]|$)")
    private static let valueEnd = CharacterSet(charactersIn: "&#\"'").union(.whitespacesAndNewlines)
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

    /// The text without credentials (`Bearer`, a JWT, the field of an object written in the text and the parameter with
    /// a secret's name), always, and without cards, CPF and CNPJ when `patterns` is on. The order matters: a document
    /// replaced in the middle of a JWT would break it apart, and in `authorization:Bearer abc` the field and the
    /// parameter only go up to the space.
    func text(_ value: String) -> String {
        var out = value
        if out.unicodeScalars.count > Redact.maxString {
            out = String(String.UnicodeScalarView(out.unicodeScalars.prefix(Redact.maxString))) + "…"
        }
        out = Redact.replace(Redact.bearer, in: out) { token in
            let whole = NSRange(location: 0, length: (token as NSString).length)
            return Redact.word.firstMatch(in: token, range: whole) == nil
        }
        if out.contains("eyJ") { out = Redact.replace(Redact.jwt, in: out) { _ in true } }
        if out.utf8.contains(where: { $0 == 0x3A || $0 == 0x3D }) { out = ObjectText.hide(out, self) }  // a colon or an equals sign
        if patterns, out.unicodeScalars.contains(where: { ("0"..."9").contains($0) }) {
            out = Redact.replace(Redact.digitRun, in: out, where: Redact.isDocument)
        }
        return out.contains("=") ? Redact.hideParams(out) : out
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
    private static func hideParams(_ text: String) -> String {
        let source = text as NSString
        var found: [NSRange] = []
        var end = 0
        for match in param.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            // what is inside a secret's value has already gone with it
            guard match.range.location >= end else { continue }
            let name = source.substring(with: match.range(at: 1)).lowercased()
            guard secretWords.contains(where: name.contains) else { continue }
            let start = match.range.location + match.range.length
            let rest = NSRange(location: start, length: source.length - start)
            if alreadyHidden.firstMatch(in: text, options: .anchored, range: rest) != nil { continue }
            let stop = source.rangeOfCharacter(from: valueEnd, options: [], range: rest)
            end = stop.location == NSNotFound ? source.length : stop.location
            found.append(NSRange(location: start, length: end - start))
        }
        return hide(found, in: source) ?? text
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
                (text(key), isSecretName(key) ? .string(Redact.redacted) : walk(item, depth: depth + 1))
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
