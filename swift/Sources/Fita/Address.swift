import Foundation

/// The address of a request as a span carries it (`urls` in `contract/device_spans.json`): without the query, the
/// fragment and the user and password, and with the path clean.
struct Address: Equatable {
    /// The hosts that carry the secret in the path (`contract/breadcrumbs.json`); `*.` takes the subdomains.
    static let secretHosts = [
        "hooks.slack.com", "discord.com", "discordapp.com", "api.telegram.org", "webhook.office.com", "*.webhook.office.com",
        "outlook.office.com",
    ]
    /// A segment this long with letters and digits mixed is a token, a key or an id; this long, whatever it has.
    static let minMixed = 16
    static let minAny = 32
    private static let maxLength = 1000
    private static let hidden = "[redacted]"

    let url: String
    let path: String

    /// `nil` for what is not HTTP or cannot be read.
    init?(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = text.range(of: "://") else { return nil }
        let scheme = text[..<colon.lowerBound].lowercased()
        guard scheme == "http" || scheme == "https" else { return nil }
        let rest = text[colon.upperBound...].prefix { $0 != "?" && $0 != "#" }
        let authority = rest.prefix { $0 != "/" }
        // some readers take a backslash for a slash, and the host would be another one
        guard !authority.contains("\\"), let (host, port) = Address.hostAndPort(authority) else { return nil }
        let isDefault = port.isEmpty || port == (scheme == "https" ? "443" : "80")
        let raw = rest[authority.endIndex...]
        path = Address.clean(raw.isEmpty ? "/" : String(raw), at: host).cut(Address.maxLength)
        url = "\(scheme)://\(host)\(isDefault ? "" : ":\(port)")\(path)".cut(Address.maxLength)
    }

    /// Without the user and the password.
    private static func hostAndPort(_ authority: Substring) -> (host: String, port: Substring)? {
        let place = authority.lastIndex(of: "@").map { authority[authority.index(after: $0)...] } ?? authority
        var host = place.prefix { $0 != ":" }
        if place.hasPrefix("[") {
            guard let end = place.firstIndex(of: "]") else { return nil }
            host = place[...end]
            guard host.dropFirst().dropLast().allSatisfy({ $0.isHexDigit || $0 == ":" || $0 == "." }) else { return nil }
        } else if host.contains(where: { $0.isWhitespace || $0 == "[" || $0 == "]" }) {
            return nil
        }
        let after = place[host.endIndex...]
        let port = after.dropFirst()
        guard !host.isEmpty, after.isEmpty || after.hasPrefix(":"), port.count <= 5, port.allSatisfy(\.isASCIIDigit) else { return nil }
        return (host.lowercased(), port)
    }

    private static func clean(_ path: String, at host: String) -> String {
        if isSecret(host: host) { return path == "/" ? path : "/\(hidden)" }
        return path.split(separator: "/", omittingEmptySubsequences: false).map { piece in
            // a backslash separates like a slash
            piece.split(separator: "\\", omittingEmptySubsequences: false).map { segment -> String in
                isSecret(segment: segment) ? hidden : segment.map { $0.isWhitespace ? "%20" : String($0) }.joined()
            }.joined(separator: "/")
        }.joined(separator: "/")
    }

    private static func isSecret(host: String) -> Bool {
        secretHosts.contains { $0.hasPrefix("*.") ? host.hasSuffix($0.dropFirst()) : host == $0 }
    }

    private static func isSecret(segment: Substring) -> Bool {
        segment.utf16.count >= minAny || segment.contains("@") || segment.contains(":") || segment.contains("%40") || segment.isMixed
    }
}

extension Screen {
    private static let maxTemplate = 300

    /// The template of a screen's name (`screens` in `contract/device_spans.json`): `/order/:id`, also when the app gave
    /// `/order/8123`. Empty without a name.
    static func template(_ name: String?) -> String {
        let path = (name ?? "").prefix { $0 != "?" && $0 != "#" }.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.isEmpty { return "" }
        let pieces = path.drop { $0 == "/" }.split(separator: "/", omittingEmptySubsequences: false)
        return ("/" + pieces.map { isFilled($0) ? ":id" : String($0) }.joined(separator: "/")).cut(maxTemplate)
    }

    /// Whether this piece came filled in. A template's parameter (`:id`) starts with a colon.
    private static func isFilled(_ piece: Substring) -> Bool {
        if piece.first?.isASCIIDigit == true, piece.allSatisfy({ $0.isASCIIDigit || " .-_+()".contains($0) }) { return true }
        if piece.contains("@") || piece.dropFirst().contains(":") { return true }
        let lower = piece.lowercased()
        if lower.contains("%40") || lower.contains("%3a") || UUID(uuidString: lower) != nil { return true }
        return piece.split(whereSeparator: { "-_.".contains($0) }).contains(where: \.isMixed)
    }
}

extension Character {
    fileprivate var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}

extension Substring {
    /// A long piece with letters and digits mixed: a token, a key or an id.
    fileprivate var isMixed: Bool {
        utf16.count >= Address.minMixed && contains(where: \.isASCIIDigit)
            && contains { ("a"..."z").contains($0) || ("A"..."Z").contains($0) }
    }
}

extension String {
    fileprivate func cut(_ max: Int) -> String { String(prefix(max)) }
}
