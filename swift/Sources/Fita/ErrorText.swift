import Foundation

// The message of an error.
extension ErrorReport {
    /// The type and the message of a Swift or Foundation error.
    static func describe(_ error: Error) -> (type: String, value: String) {
        let ns = error as NSError
        let isObjC = type(of: error as Any) is NSError.Type
        let type = isObjC ? "\(ns.domain) \(ns.code)" : String(reflecting: Swift.type(of: error as Any))
        let own = message(error, ns, isObjC: isObjC)
        return (type, own.isEmpty ? innerMessages(error) : withoutSQL(own))
    }

    private static func message(_ error: Error, _ ns: NSError, isObjC: Bool) -> String {
        if !isObjC, let text = (error as? LocalizedError)?.errorDescription { return text }
        if let text = ns.userInfo[NSLocalizedDescriptionKey] as? String { return text }
        if isObjC { return inner(error).isEmpty ? ns.localizedDescription : "" }
        return DecodingFailure(error)?.text ?? ErrorWriter.text(error)
    }

    /// The messages inside an error that gathers others and has none of its own.
    private static func innerMessages(_ error: Error) -> String {
        var texts: [String] = []
        // what is inside another group stays out: a group inside itself would never end
        for item in inner(error) where inner(item).isEmpty {
            let text = describe(item).value
            if !text.isEmpty, !texts.contains(text) { texts.append(text) }
        }
        return texts.prefix(3).joined(separator: "; ")
    }

    /// GRDB ends its message with the query, and its arguments when the app asked for them: a row's values. In any other
    /// text, `DriverText` hides them.
    static let query = " - while executing `"

    private static func withoutSQL(_ text: String) -> String {
        text.range(of: query).map { String(text[..<$0.lowerBound]) } ?? text
    }
}

/// What `Codable` could not read or write. Swift's own text of it carries the value that came (`Cannot initialize Plan
/// from invalid String value …`) and the whole `userInfo` of what caused it.
struct DecodingFailure {
    let name: String
    let path: [CodingKey]
    let reason: String
    let cause: Error?

    init?(_ error: Error) {
        switch error {
        case DecodingError.typeMismatch(_, let c): self.init("typeMismatch", c)
        case DecodingError.valueNotFound(_, let c): self.init("valueNotFound", c)
        case DecodingError.keyNotFound(let key, let c): self.init("keyNotFound(\(key.stringValue))", c)
        case DecodingError.dataCorrupted(let c): self.init("dataCorrupted", c)
        case EncodingError.invalidValue(_, let c):
            self.init(name: "invalidValue", path: c.codingPath, reason: c.debugDescription, cause: c.underlyingError)
        default: return nil
        }
    }

    private init(_ name: String, _ c: DecodingError.Context) {
        self.init(name: name, path: c.codingPath, reason: c.debugDescription, cause: c.underlyingError)
    }

    private init(name: String, path: [CodingKey], reason: String, cause: Error?) {
        self.name = name
        self.path = path
        self.reason = reason
        self.cause = cause
    }

    /// `typeMismatch at items.0.price: Expected to decode Int but found a string instead.`
    var text: String {
        let place = path.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
        // `Cannot initialize Plan from invalid String value gold`: what comes after is the value
        let from = reason.range(of: " from invalid ")
        let value = from.flatMap { reason.range(of: " value ", range: $0.upperBound..<reason.endIndex) }
        let safe = value.map { reason[..<$0.upperBound] + Redact.redacted } ?? reason
        return "\(name)\(place.isEmpty ? "" : " at \(place)"): \(safe)"
    }
}

/// The text of an error with no message of its own: Swift's (`outOfStock(order: 88231)`), except where it carries
/// another error. Swift writes a Foundation error with its whole `userInfo`, the failed address included; here, it is
/// its type and message.
enum ErrorWriter {
    private static let maxDepth = 5
    private static let maxChildren = 50

    static func text(_ error: Error) -> String {
        if let stored = stored(error) { return stored.localizedDescription }
        return carriesError(error, depth: 0) ? write(error, depth: 0) : String(describing: error)
    }

    /// The Foundation error a `URLError` or a `CocoaError` is made of.
    private static func stored(_ value: Any) -> NSError? {
        Mirror(reflecting: value).children.first { $0.label == "_nsError" }?.value as? NSError
    }

    /// Whether the app wrote the text of this type.
    private static func hasText(_ value: Any, _ style: Mirror.DisplayStyle?) -> Bool {
        switch style {
        case .struct?, .class?, .enum?: return value is CustomStringConvertible
        case nil: return true
        default: return false
        }
    }

    private static func carriesError(_ value: Any, depth: Int) -> Bool {
        if depth > 0, value is Error { return true }
        let mirror = Mirror(reflecting: value)
        if depth > maxDepth || hasText(value, mirror.displayStyle) { return false }
        return mirror.children.prefix(maxChildren).contains { carriesError($0.value, depth: depth + 1) }
    }

    private static func write(_ value: Any, depth: Int) -> String {
        if depth > 0, let error = value as? Error {
            let (type, text) = ErrorReport.describe(error)
            return "\(type): \(text)"
        }
        let mirror = Mirror(reflecting: value)
        if depth > maxDepth { return "…" }
        if hasText(value, mirror.displayStyle) {
            var out = ""
            debugPrint(value, terminator: "", to: &out)
            return out
        }
        let items = mirror.children.prefix(maxChildren).map { child -> String in
            let text = write(child.value, depth: depth + 1)
            // the values of a case, and an item with no name, are `.0`
            guard let label = child.label, !label.hasPrefix("."), mirror.displayStyle != .enum else { return text }
            return "\(label): \(text)"
        }
        let list = items.joined(separator: ", ")
        switch mirror.displayStyle {
        case .enum?:
            guard let name = mirror.children.first?.label else { return String(describing: value) }
            return name + (list.hasPrefix("(") ? list : "(\(list))")
        case .struct?, .class?: return "\(type(of: value))(\(list))"
        case .optional?: return items.isEmpty ? "nil" : "Optional(\(list))"
        case .tuple?: return "(\(list))"
        default: return "[\(list)]"
        }
    }
}
