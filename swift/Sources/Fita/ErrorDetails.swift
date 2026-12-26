import Foundation

// What an error says besides its type, message and stack (`contract/error_details.json`), and the errors tied to it.
extension ErrorReport {
    static let maxValues = 10
    private static let maxText = 200
    /// A closed list, and never everything on the error: `userInfo` also holds the whole request, the file's path and
    /// the value that did not pass a validation.
    private static let details: Set<String> = [
        "code", "errno", "syscall", "hostname", "address", "port", "status", "statusCode", "severity", "sqlState", "schema", "table",
        "column", "constraint",
    ]
    /// Foundation's `NSMultipleUnderlyingErrorsKey`, which Linux does not have.
    static let multipleErrorsKey = "NSMultipleUnderlyingErrorsKey"

    /// The error that caused this one.
    static func cause(_ error: Error) -> Error? {
        if let cause = (error as NSError).userInfo[NSUnderlyingErrorKey] as? Error { return cause }
        return DecodingFailure(error)?.cause
    }

    /// The errors inside one that gathers several (`NSMultipleUnderlyingErrorsKey`, or an `errors` field).
    static func inner(_ error: Error) -> [Error] {
        let list = (error as NSError).userInfo[multipleErrorsKey] ?? fields(error).first { $0.0 == "errors" }?.1
        return Array((list as? [Error] ?? []).prefix(maxValues))
    }

    /// What the error's own type names: the fields of a struct or a class, or the values of the case of an enum.
    private static func fields(_ error: Error) -> [(String, Any)] {
        if type(of: error as Any) is NSError.Type { return [] }
        var mirror = Mirror(reflecting: error)
        if mirror.displayStyle == .enum {
            guard let values = mirror.children.first?.value else { return [] }
            mirror = Mirror(reflecting: values)
            guard mirror.displayStyle == .tuple else { return [] }
        }
        return mirror.children.prefix(50).compactMap { child in child.label.map { ($0, child.value) } }
    }

    /// The details on this error alone, sorted by name.
    static func ownDetails(_ error: Error) -> [(String, JSON)] {
        let ns = error as NSError
        var found: [String: JSON] = [:]
        func add(_ name: String, _ value: Any?) {
            if found[name] == nil, details.contains(name), let value = detail(value) { found[name] = value }
        }
        for (name, value) in fields(error) { add(name, value) }
        for name in details { add(name, ns.userInfo[name]) }
        // the code of a Swift enum is only the position of the case
        if hasDomain(error, ns) {
            add("code", ns.code)
            if ns.domain == NSPOSIXErrorDomain { add("errno", ns.code) }
        }
        // of the address that failed, only who did not answer: the path and the query may hold anything
        if let url = ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL {
            add("hostname", url.host)
            add("port", url.port)
        }
        return found.sorted { $0.key < $1.key }
    }

    /// Whether the error has a domain and a code somebody chose, and not the ones Swift makes up from the type.
    private static func hasDomain(_ error: Error, _ ns: NSError) -> Bool {
        let type = Swift.type(of: error as Any)
        return type is NSError.Type || (error is CustomNSError && ns.domain != String(reflecting: type))
    }

    /// A text or a number; a flag and a list are not details.
    private static func detail(_ value: Any?) -> JSON? {
        switch JSON.from(value) {
        case .string(let text) where !text.isEmpty && !(value is Error): return .string(String(text.prefix(maxText)))
        case .int(let number): return .int(number)
        case .double(let number) where number.isFinite: return .double(number)
        default: return nil
        }
    }

    /// The details of the error and of what caused it, as `error.<name>`: the closest to the error the app saw wins.
    static func allDetails(_ error: Error) -> [(String, JSON)] {
        var out: [(String, JSON)] = []
        var waiting = [error]
        var read = 0
        while read < min(waiting.count, maxValues) {
            let current = waiting[read]
            read += 1
            for (name, value) in ownDetails(current) where !out.contains(where: { $0.0 == "error.\(name)" }) {
                out.append(("error.\(name)", value))
            }
            waiting += inner(current)
            if let cause = cause(current) { waiting.append(cause) }
        }
        return out
    }

    /// An error as a field of a log: what it is, its details, what caused it and the errors inside.
    static func plain(_ error: Error, depth: Int = 0) -> JSON {
        let (type, value) = describe(error)
        var out: [(String, JSON)] = [("type", .string(type)), ("message", .string(value))]
        out += ownDetails(error)
        if depth + 1 < maxCauses {
            if let cause = cause(error) { out.append(("cause", plain(cause, depth: depth + 1))) }
            // only at the first level: ten errors with ten inside each one would never end
            let errors = depth == 0 ? inner(error) : []
            if !errors.isEmpty { out.append(("errors", .array(errors.map { plain($0, depth: maxCauses) }))) }
        }
        return .object(out)
    }
}
