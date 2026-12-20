import Foundation

/// The project's key and the ingest host (`contract/keys.json`).
///
/// The key tells the region and the kind: `fita_<region>_sec_…` (the secret one, server only) and
/// `fita_<region>_pub_…` (the public one, for mobile). The public API's (`_api_`) does not send data. The address
/// is the region's or the `host` from the configuration, only over HTTPS; HTTP is accepted only for the machine
/// itself, because the key goes in every request.
struct Key: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case secret
        case `public`
    }

    let value: String
    let region: String
    let kind: Kind

    /// The key that was read, or the reason why it cannot be used.
    static func parse(_ raw: String?) -> Result<Key, KeyError> {
        guard let raw else { return .failure(.message("no key")) }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return .failure(.message("no key")) }
        let bytes = Array(value.utf8)
        func lower(_ byte: UInt8) -> Bool { (97...122).contains(byte) }
        func body(_ byte: UInt8) -> Bool {
            (48...57).contains(byte) || (65...90).contains(byte) || lower(byte) || byte == 95 || byte == 45
        }
        let shape = bytes.count >= 12 && value.hasPrefix("fita_") && lower(bytes[5]) && lower(bytes[6]) && bytes[7] == 95
        if shape, bytes.count >= 12, String(decoding: bytes[8..<12], as: UTF8.self) == "api_" {
            return .failure(.message("the public API key does not send data: use the project's ingest key"))
        }
        let kind = shape ? String(decoding: bytes[8..<min(12, bytes.count)], as: UTF8.self) : ""
        let rest = bytes.dropFirst(12)
        guard shape, kind == "sec_" || kind == "pub_", (8...200).contains(rest.count), rest.allSatisfy(body) else {
            return .failure(.message("the key is not in Fita's format (fita_br_pub_…)"))
        }
        return .success(Key(value: value, region: String(decoding: bytes[5..<7], as: UTF8.self), kind: kind == "sec_" ? .secret : .public))
    }

    /// The address of the key's region.
    static func regionHost(_ region: String) -> String {
        "https://in-\(region).fita.sh"
    }

    /// The ingest host, without a trailing slash, or `nil` if it is not safe.
    static func safeHost(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.contains(where: { $0 == " " || !$0.isASCII }),
            let parts = URLComponents(string: text),
            let scheme = parts.scheme?.lowercased(),
            var host = parts.host?.lowercased(), !host.isEmpty
        else { return nil }
        if parts.user != nil || parts.password != nil { return nil }
        if let query = parts.query, !query.isEmpty { return nil }
        if let fragment = parts.fragment, !fragment.isEmpty { return nil }
        if host.contains(":"), !host.hasPrefix("[") { host = "[\(host)]" }
        let local = ["localhost", "127.0.0.1", "[::1]"].contains(host)
        guard scheme == "https" || (scheme == "http" && local) else { return nil }
        var origin = "\(scheme)://\(host)"
        if let port = parts.port, !(scheme == "https" && port == 443), !(scheme == "http" && port == 80) {
            origin += ":\(port)"
        }
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        // `URLComponents`' `host` comes decoded (`a%20b` becomes `a b`), and the address built with it may not
        // exist
        return URL(string: origin + path) == nil ? nil : origin + path
    }
}

enum KeyError: Error, Equatable {
    case message(String)

    var text: String {
        switch self {
        case .message(let text): return text
        }
    }
}
