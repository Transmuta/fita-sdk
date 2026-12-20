import Foundation

/// The log: the app's fields and, on top, the SDK's (the service, the environment, the version, the user and the variants).
struct Logs {
    let config: Config
    let scope: Locked<Scope>
    let outbox: Outbox
    let now: @Sendable () -> Date

    /// `origin` is the name of the logging system it came from (swift-log's `label`).
    func put(_ level: FitaLogLevel, _ message: String, _ fields: [String: Any]?, origin: String?) {
        guard level >= config.logLevel else { return }
        // outside the lock: reading an object of the app's runs its code
        var log = fields.map { JSON.from($0, first: Redact.isLogField) } ?? .object([])
        for (name, value) in base(level, message, origin) { log = log.setting(name, value) }
        outbox.put(.log, log, priority: level.rawValue)
    }

    private func base(_ level: FitaLogLevel, _ message: String, _ origin: String?) -> [(String, JSON)] {
        var fields: [(String, JSON)] = [
            ("service", .string(config.service)), ("env", .string(config.env)), ("dt", .date(now())),
            ("level", .string(level.name)), ("message", .string(message)),
        ]
        if let release = config.release { fields.append(("release", .string(release))) }
        let (person, variants) = scope.withLock { ($0.person, $0.variantFields) }
        if let person { fields.append(("user_id", .string(person.id))) }
        fields += variants
        if let origin { fields.append(("logger", .string(origin))) }
        return fields
    }
}
