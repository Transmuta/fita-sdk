import Foundation

extension JSON {
    /// The app's value (`[String: Any]`, a number, text, a date, a struct…) as JSON. Never fails: what does not
    /// have a JSON form becomes text. A struct and a class become an object by the names of their properties, so that
    /// redaction hides `password` and `token` by name in there too.
    ///
    /// Runs the app's code (`description`, `customMirror`): never call it holding a lock.
    static func from(_ value: Any?) -> JSON {
        var reader = ValueReader()
        return reader.read(value, depth: 0)
    }

    /// The fields of an item (the app's in a log, or what `beforeSend` returned), with the ones in `first` in front:
    /// past the reading cap, the last ones are left out.
    static func from(_ fields: [String: Any], first: (String) -> Bool) -> JSON {
        let names = fields.keys.sorted()
        var reader = ValueReader()
        return reader.object((names.filter(first) + names.filter { !first($0) }).lazy.map { ($0, fields[$0]) }, depth: 1)
    }

    /// The date as text, or `null` for one that does not exist (like JS).
    static func date(_ date: Date) -> JSON {
        isoDate(date).map(JSON.string) ?? .null
    }

    /// The value as the app sees it in `beforeSend`: `[String: Any]`, `[Any]`, `String`, a number.
    func toAny() -> Any {
        switch self {
        case .null: return NSNull()
        case .bool(let value): return value
        case .int(let value): return Int(truncatingIfNeeded: value)
        case .double(let value): return value
        case .string(let value): return value
        case .array(let items): return items.map { $0.toAny() }
        case .object(let members):
            var out: [String: Any] = [:]
            for (key, value) in members { out[key] = value.toAny() }
            return out
        }
    }
}

/// Reads a value of the app's, with two brakes against what does not end: an object that is inside itself becomes
/// `[circular]`, and after `maxNodes` values the rest becomes `[…]`. The depth cap alone is not enough: in a
/// graph in which each object points to ten others, ten levels are ten billion values.
private struct ValueReader {
    /// With this many values, the item is already over the 64 KB of a public key request, and Fita would reject it.
    static let maxNodes = 50_000

    private var nodes = 0
    /// The objects between the root and the current value.
    private var path = Set<ObjectIdentifier>()

    mutating func read(_ value: Any?, depth: Int) -> JSON {
        guard let value = ValueReader.unwrap(value) else { return .null }
        nodes += 1
        if depth > Redact.maxDepth + 1 || nodes > ValueReader.maxNodes { return .string("[…]") }
        // each question in `simple` converts a Swift list or dictionary whole, with all that is inside: one with 100,000
        // items took almost 1 s
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .collection, !(type(of: value) is AnyClass) {
            return array(mirror.children.lazy.map(\.value), depth: depth + 1)
        }
        if mirror.displayStyle != .dictionary, let simple = ValueReader.simple(value) { return simple }
        guard type(of: value) is AnyClass else { return compound(value, depth: depth + 1) }
        let id = ObjectIdentifier(value as AnyObject)
        guard path.insert(id).inserted else { return .string("[circular]") }
        defer { path.remove(id) }
        return compound(value, depth: depth + 1)
    }

    /// What becomes a single value, without looking inside.
    private static func simple(_ value: Any) -> JSON? {
        switch value {
        case let json as JSON: return json
        case let text as String: return .string(text)
        case let text as Substring: return .string(String(text))
        case let character as Character: return .string(String(character))
        case let date as Date: return .date(date)
        case let url as URL: return .string(url.absoluteString)
        case let uuid as UUID: return .string(uuid.uuidString)
        case let data as Data: return .string("[\(data.count) bytes]")
        case is NSNull: return .null
        default: break
        }
        if let number = exactNumber(value) { return number }
        if let error = value as? Error { return ErrorReport.plain(error) }
        return nil
    }

    /// The list, the dictionary, the struct or the class. Reads twice redaction's caps, which cuts afterwards.
    private mutating func compound(_ value: Any, depth: Int) -> JSON {
        if let map = value as? [String: Any] {
            return object(map.keys.sorted().lazy.map { ($0, map[$0]) }, depth: depth)
        }
        if let map = value as? [AnyHashable: Any] {
            return object(map.map { (String(describing: $0.key.base), $0.value) }.sorted { $0.0 < $1.0 }, depth: depth)
        }
        if let list = value as? [Any] { return array(list, depth: depth) }
        let mirror = Mirror(reflecting: value)
        switch mirror.displayStyle {
        case .struct?, .class?:
            let fields = mirror.children.prefix(Redact.maxKeys * 2)
            return object(fields.compactMap { child in child.label.map { ($0, child.value) } }, depth: depth)
        case .tuple? where mirror.children.prefix(Redact.maxItems).contains { $0.label.map { !$0.hasPrefix(".") } ?? false }:
            // `(id: 7, password: "x")`: in a list, the name would be lost, and the password would go out. An unnamed item is `.1`
            return object(mirror.children.lazy.map { (String(($0.label ?? "").drop { $0 == "." }), $0.value) }, depth: depth)
        case .collection?, .set?, .tuple?:
            return array(mirror.children.lazy.map(\.value), depth: depth)
        default:
            return .string(String(describing: value))
        }
    }

    fileprivate mutating func object(_ fields: some Sequence<(String, Any?)>, depth: Int) -> JSON {
        var members: [(String, JSON)] = []
        for (name, value) in fields.prefix(Redact.maxKeys * 2) { members.append((name, read(value, depth: depth))) }
        return .object(members)
    }

    private mutating func array(_ values: some Sequence<Any>, depth: Int) -> JSON {
        var items: [JSON] = []
        for value in values.prefix(Redact.maxItems * 2) { items.append(read(value, depth: depth)) }
        return .array(items)
    }

    /// An `Optional<Any>` kept inside an `Any`: the value inside, or `nil`.
    private static func unwrap(_ value: Any?) -> Any? {
        guard let value else { return nil }
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle == .optional else { return value }
        guard let inner = mirror.children.first?.value else { return nil }
        return unwrap(inner)
    }

    /// The number by its exact type: on Darwin, `1 as Any as? Bool` can succeed through the `NSNumber` bridge.
    private static func exactNumber(_ value: Any) -> JSON? {
        switch value {
        case let v as Bool where type(of: value) == Bool.self: return .bool(v)
        case let v as Int where type(of: value) == Int.self: return .int(Int64(v))
        case let v as Int8 where type(of: value) == Int8.self: return .int(Int64(v))
        case let v as Int16 where type(of: value) == Int16.self: return .int(Int64(v))
        case let v as Int32 where type(of: value) == Int32.self: return .int(Int64(v))
        case let v as Int64 where type(of: value) == Int64.self: return .int(v)
        case let v as UInt where type(of: value) == UInt.self: return v <= UInt(Int64.max) ? .int(Int64(v)) : .double(Double(v))
        case let v as UInt8 where type(of: value) == UInt8.self: return .int(Int64(v))
        case let v as UInt16 where type(of: value) == UInt16.self: return .int(Int64(v))
        case let v as UInt32 where type(of: value) == UInt32.self: return .int(Int64(v))
        case let v as UInt64 where type(of: value) == UInt64.self: return v <= UInt64(Int64.max) ? .int(Int64(v)) : .double(Double(v))
        case let v as Double where type(of: value) == Double.self: return .double(v)
        case let v as Float where type(of: value) == Float.self: return .double(Double(v))
        case let v as Decimal: return .double(NSDecimalNumber(decimal: v).doubleValue)
        default: break
        }
        // above the largest Int64, `int64Value` would wrap around and come out negative
        if let number = value as? NSNumber, String(cString: number.objCType) == "Q", number.uint64Value > UInt64(Int64.max) {
            return .double(number.doubleValue)
        }
        #if canImport(ObjectiveC)
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            if CFNumberIsFloatType(number) { return .double(number.doubleValue) }
            return .int(number.int64Value)
        }
        #else
        if let number = value as? NSNumber {
            let kind = String(cString: number.objCType)
            if kind == "f" || kind == "d" { return .double(number.doubleValue) }
            return .int(number.int64Value)
        }
        #endif
        return nil
    }
}
