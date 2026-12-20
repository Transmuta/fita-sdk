import FitaCrash
import Foundation

/// The error in Sentry's format, which Fita's ingestion reads (`POST /api/1/envelope/`).
///
/// The chain of causes comes from `NSUnderlyingErrorKey`, Foundation's way of saying "caused by", and goes from
/// the deepest cause to the error the app saw, which comes last (`contract/errors.json`). The stack goes with the
/// addresses and the loaded images, for the translation into names to be done later, by the dSYM; no variables
/// and no source code.
enum ErrorReport {
    static let maxCauses = 5
    static let maxFrames = 100

    /// The type and the message of a Swift or Foundation error.
    static func describe(_ error: Error) -> (type: String, value: String) {
        let ns = error as NSError
        let isObjC = type(of: error as Any) is NSError.Type
        if isObjC {
            let message = (ns.userInfo[NSLocalizedDescriptionKey] as? String) ?? ns.localizedDescription
            return ("\(ns.domain) \(ns.code)", message)
        }
        let type = String(reflecting: Swift.type(of: error as Any))
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return (type, description)
        }
        if let message = ns.userInfo[NSLocalizedDescriptionKey] as? String {
            return (type, message)
        }
        return (type, String(describing: error))
    }

    /// The error and its causes, from the app's error to the deepest one.
    static func chain(_ error: Error) -> [Error] {
        var chain: [Error] = []
        var current: Error? = error
        var seen = Set<ObjectIdentifier>()
        while let item = current, chain.count < 32 {
            let ns = item as NSError
            if type(of: item as Any) is AnyClass {
                if seen.contains(ObjectIdentifier(ns)) { break }
                seen.insert(ObjectIdentifier(ns))
            }
            chain.append(item)
            current = ns.userInfo[NSUnderlyingErrorKey] as? Error
        }
        return chain
    }

    /// The chain as the app sees it (the error first) in Sentry's `exception.values`: from the deepest cause to the
    /// error, with at most 5, keeping the 5 closest to the app's error.
    static func ordered<T>(_ chain: [T]) -> [T] {
        Array(chain.prefix(maxCauses).reversed())
    }

    /// The `exception.values` of an error, with the stack (the addresses) on the last one, the one the app saw.
    static func values(_ error: Error, addresses: [UInt], images: [Image], handled: Bool, mechanism: String) -> [JSON] {
        var values = ordered(chain(error)).map { item -> JSON in
            let (type, value) = describe(item)
            return .object([("type", .string(type)), ("value", .string(value))])
        }
        if let last = values.popLast() {
            values.append(decorate(last, addresses: addresses, images: images, handled: handled, mechanism: mechanism))
        }
        return values
    }

    /// The stack and the `mechanism` on the exception's value.
    static func decorate(_ value: JSON, addresses: [UInt], images: [Image], handled: Bool, mechanism: String, meta: JSON? = nil) -> JSON {
        var out = value
        let frames = self.frames(addresses, images: images)
        if !frames.isEmpty { out = out.setting("stacktrace", .object([("frames", .array(frames))])) }
        var mechanismJSON: [(String, JSON)] = [("type", .string(mechanism)), ("handled", .bool(handled))]
        if let meta { mechanismJSON.append(("meta", meta)) }
        return out.setting("mechanism", .object(mechanismJSON))
    }

    /// Sentry's frames, from the oldest to the newest (the last one is where it broke), from the addresses, which go
    /// from the newest to the oldest.
    static func frames(_ addresses: [UInt], images: [Image]) -> [JSON] {
        let main = images.first
        return addresses.prefix(maxFrames).reversed().map { address in
            var frame: [(String, JSON)] = [("instruction_addr", .string(hex(address)))]
            if let image = images.first(where: { $0.contains(address) }) {
                frame.append(("image_addr", .string(hex(UInt(image.address)))))
                frame.append(("package", .string(image.name)))
                frame.append(("module", .string(image.shortName)))
                frame.append(("in_app", .bool(image == main)))
            } else {
                frame.append(("in_app", .bool(false)))
            }
            return .object(frame)
        }
    }

    /// The event of an error: what happened (`values`, the stack) with who the user was, the version and the device
    /// (`scope`, the one from `Scope.report`, the current one or the one recorded before the app crashed).
    static func event(
        id: String, time: Double, level: String, values: [JSON], scope: JSON, extra: JSON? = nil, sdk: JSON,
        images: [Image], stack: [UInt]
    ) -> JSON {
        var event: [(String, JSON)] = [
            ("event_id", .string(id)),
            ("timestamp", .double(time)),
            ("platform", .string("cocoa")),
            ("level", .string(level)),
            ("environment", scope["env"] ?? .string("production")),
            ("exception", .object([("values", .array(values))])),
            ("tags", scope["tags"] ?? .object([])),
        ]
        if let extra { event.append(("extra", extra)) }
        event += [("contexts", scope["contexts"] ?? .object([])), ("sdk", sdk)]
        for field in ["release", "user"] {
            if let value = scope[field], value != .null { event.append((field, value)) }
        }
        // only the images in the stack: an app has hundreds
        let used = images.filter { image in stack.contains(where: image.contains) }
        if !used.isEmpty { event.append(("debug_meta", .object([("images", .array(used.map(\.json)))]))) }
        return .object(event)
    }

    static func hex(_ value: UInt) -> String {
        "0x" + String(value, radix: 16)
    }

    /// The frames of the current thread, from the newest to the oldest, without the SDK's own (`skip`).
    static func currentStack(skip: Int) -> [UInt] {
        var buffer = [UInt](repeating: 0, count: 128)
        let count = buffer.withUnsafeMutableBufferPointer { fita_stack($0.baseAddress, 128) }
        return Array(buffer.prefix(count).dropFirst(skip))
    }

    // MARK: - The envelope

    /// An event id: 32 lowercase hexadecimal characters, as Sentry asks for.
    static func eventId() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// The id that always comes out the same from the same bytes (64-bit FNV-1a, twice, with different starts).
    static func eventId(of data: Data) -> String {
        [0xCBF2_9CE4_8422_2325, 0x8422_2325_CBF2_9CE4].map { (start: UInt64) in
            let hash = data.reduce(start) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 }
            let text = String(hash, radix: 16)
            return String(repeating: "0", count: 16 - text.count) + text
        }.joined()
    }

    /// Sentry's envelope with one event: the header, the item's header and the event, one per line. `length` is the
    /// size of the event in bytes of UTF-8.
    static func envelope(_ event: JSON, eventId: String, sdk: JSON, now: Date = Date()) -> String {
        let body = event.text
        let header = JSON.object([("event_id", .string(eventId)), ("sent_at", .date(now)), ("sdk", sdk)])
        let item = JSON.object([("type", .string("event")), ("length", .int(Int64(body.utf8.count)))])
        return "\(header.text)\n\(item.text)\n\(body)\n"
    }
}
