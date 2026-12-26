import Foundation

/// Regular expressions the app wrote in an option.
struct Expressions: @unchecked Sendable {
    private let compiled: [NSRegularExpression]
    /// The ones that do not compile, and for that reason were left out.
    let invalid: [String]

    init(_ sources: [String]) {
        var compiled: [NSRegularExpression] = []
        var invalid: [String] = []
        for source in sources {
            if let regex = try? NSRegularExpression(pattern: source) { compiled.append(regex) } else { invalid.append(source) }
        }
        self.compiled = compiled
        self.invalid = invalid
    }

    var isEmpty: Bool { compiled.isEmpty }

    /// Whether one of them finds itself in the text.
    func match(_ text: String) -> Bool {
        if compiled.isEmpty { return false }
        let range = NSRange(text.startIndex..., in: text)
        return compiled.contains { $0.firstMatch(in: text, range: range) != nil }
    }
}

/// The errors that never go to Fita (`contract/ignore_errors.json`), by their type or message. An empty text matches
/// nothing: it would ignore every error.
struct IgnoredErrors: Sendable {
    let texts: [String]
    let expressions: Expressions

    init(_ texts: [String], _ expressions: [String]) {
        self.texts = texts.filter { !$0.isEmpty }
        self.expressions = Expressions(expressions)
    }

    func match(type: String, message: String) -> Bool {
        if texts.isEmpty, expressions.isEmpty { return false }
        // the message is the end of it, and an expression with `^` may want either
        let whole = "\(type): \(message)"
        return texts.contains(where: whole.contains) || expressions.match(message) || expressions.match(whole)
    }

    /// The one the app saw is the last of an event's `exception.values`; the causes do not count.
    func match(_ values: [JSON]?) -> Bool {
        guard let seen = values?.last else { return false }
        return match(type: seen["type"]?.string ?? "", message: seen["value"]?.string ?? "")
    }
}

/// Where the `traceparent` goes: a host and its subdomains, the beginning of an address or an expression over all of it.
struct Targets: Sendable {
    let texts: [String]
    let expressions: Expressions

    init(_ texts: [String], _ expressions: [String]) {
        self.texts = texts.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        self.expressions = Expressions(expressions)
    }

    var isEmpty: Bool { texts.isEmpty && expressions.isEmpty }

    func match(_ url: URL) -> Bool {
        let address = url.absoluteString
        let host = url.host?.lowercased() ?? ""
        let hosts = [host] + (url.port.map { ["\(host):\($0)"] } ?? [])
        return texts.contains { target in
            target.contains("://")
                ? Targets.begins(address, with: target) : hosts.contains { $0 == target || $0.hasSuffix("." + target) }
        } || expressions.match(address)
    }

    /// Whether the address starts with `target`, which ends where a part of the address ends: without that,
    /// `https://api.shop.example` would also be `https://api.shop.example.other.site`.
    static func begins(_ address: String, with target: String) -> Bool {
        let address = address.lowercased()
        guard address.hasPrefix(target) else { return false }
        let next = address.dropFirst(target.count).first
        return next == nil || target.hasSuffix("/") || next == "/" || next == "?" || next == "#"
    }
}
