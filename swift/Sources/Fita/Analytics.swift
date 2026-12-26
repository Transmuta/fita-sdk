import Foundation

/// The Analytics events: who the user is, the screens, the app's launch, the app's own events and the exposure
/// of the flags. With consent pending, none goes out or is kept.
struct Analytics {
    let config: Config
    let scope: Locked<Scope>
    let visit: Visit
    let outbox: Outbox
    let now: @Sendable () -> Date

    func identify(_ person: Scope.Person) {
        var traits: [(String, JSON)] = []
        if let email = person.email { traits.append(("email", .string(email))) }
        if let company = person.company { traits.append(("company", .string(company))) }
        if let kept = person.properties(keep: config.keepProperties) { traits.append(("properties", kept)) }
        put([("type", .string("identify")), ("traits", .object(traits))])
    }

    func track(_ name: String, _ properties: JSON) {
        put([("type", .string("event")), ("name", .string(String(name.prefix(200)))), ("properties", properties)])
    }

    /// The screen becomes the current one, and goes in every event until the next one.
    func screen(_ name: String) {
        let screen = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
        guard !screen.isEmpty else { return }
        scope.withLock { $0.screen = screen }
        pageview(screen)
    }

    func pageview(_ screen: String) {
        put([("type", .string("pageview")), ("path", .string(Screen.path(screen))), ("title", .string(screen))])
    }

    /// The app's launch, with the startup time on the first one.
    func appOpened(cold: Bool, startMillis: Int?) {
        var properties: [(String, JSON)] = [("cold", .bool(cold))]
        if let startMillis { properties.append(("start_ms", .int(Int64(startMillis)))) }
        track("app.open", .object(properties))
    }

    /// The user saw this variant. It is the first to go when the queue fills up.
    func exposure(_ flag: String, _ variant: String) {
        put([("type", .string("exposure")), ("flag", .string(flag)), ("variant", .string(variant))], priority: 1)
    }

    private func put(_ fields: [(String, JSON)], priority: Int = 2) {
        guard scope.withLock({ $0.consent == .granted }) else { return }
        visit.touch()
        let dt = now()
        let event = scope.withLock { scope in
            var data = fields
            if let person = scope.person { data.append(("person_id", .string(person.id))) }
            if let screen = scope.screen, !fields.contains(where: { $0.0 == "path" }) {
                data.append(("path", .string(Screen.path(screen))))
            }
            data += [
                ("visitor_id", .string(scope.visitorId)), ("session_id", .string(scope.sessionId)),
                ("env", .string(config.env)), ("device", .string("app")), ("dt", .date(dt)),
            ]
            return JSON.object(data)
        }
        outbox.put(.event, event, priority: priority)
    }
}

/// The name of a screen, the same in the mobile SDKs.
enum Screen {
    /// The name taken from a class, the same as in the Android SDK: without the suffix (`ViewController`,
    /// `Controller`) and in lowercase, with a hyphen between the words. `CheckoutViewController` is
    /// `checkout` (like `CheckoutActivity`), `OrderDetailViewController` is `order-detail`. The route
    /// the app named (`.fitaScreen`, `Fita.screen`) does not go through here: it stays as the app wrote it.
    static func name(fromClass raw: String) -> String {
        // a generic type (`ListViewController<Product>`) keeps the outer name
        var base = String(raw.prefix { $0 != "<" })
        if let dot = base.lastIndex(of: ".") { base = String(base[base.index(after: dot)...]) }
        for suffix in ["ViewController", "Controller"] where base.hasSuffix(suffix) && base.count > suffix.count {
            base = String(base.dropLast(suffix.count))
            break
        }
        let chars = Array(base)
        var out = ""
        for (i, c) in chars.enumerated() {
            if c.isUppercase, i > 0 {
                let prev = chars[i - 1]
                let next = i + 1 < chars.count ? chars[i + 1] : nil
                // `OrderDetail` breaks at the D, and `PIXPayment`, at the second P: the acronym stays whole
                if prev.isLowercase || prev.isNumber || (prev.isUppercase && next?.isLowercase == true) { out += "-" }
            }
            out += c.isUppercase ? c.lowercased() : String(c)
        }
        return out.isEmpty ? raw : out
    }

    /// The name as a path, with the slash in front.
    static func path(_ screen: String) -> String {
        screen.hasPrefix("/") ? screen : "/" + screen
    }
}
