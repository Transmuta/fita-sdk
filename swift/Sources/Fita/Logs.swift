import Foundation

/// The log: the app's fields and, on top, the SDK's (the service, the environment, the version, the user, the screen and
/// the variants).
struct Logs {
    let config: Config
    let scope: Locked<Scope>
    let outbox: Outbox
    let guardian: Guard
    let burst: Locked<Burst>
    let now: @Sendable () -> Date

    /// `origin` is the name of the logging system it came from (swift-log's `label`).
    func put(_ level: FitaLogLevel, _ message: String, _ fields: [String: Any]?, origin: String?) {
        guard level >= config.logLevel else { return }
        let verdict = burst.withLock { $0.admit(now(), high: level >= .warn) }
        if verdict.summary > 0 { sayDropped(verdict.summary) }
        guard verdict.keep else { return }
        // outside the lock: reading an object of the app's runs its code
        var log = fields.map { JSON.from($0, first: Redact.isLogField) } ?? .object([])
        for (name, value) in base(level, message, origin) { log = log.setting(name, value) }
        outbox.put(.log, log, priority: level.rawValue)
    }

    /// What the burst cap dropped and nobody said yet, before a flush.
    func sayDropped() {
        let dropped = burst.withLock { $0.drain() }
        if dropped > 0 { sayDropped(dropped) }
    }

    /// The SDK's own log with what the burst cap dropped, which does not count against it.
    private func sayDropped(_ count: Int) {
        let message = "fita: \(count) logs dropped by the burst cap"
        guardian.warn("burst", "\(count) logs dropped by the burst cap (the burst option). The ones over it do not reach Fita.")
        outbox.put(
            .log,
            .object(
                [
                    ("service", .string(config.service)), ("env", .string(config.env)), ("dt", .date(now())),
                    ("level", .string(FitaLogLevel.warn.name)), ("message", .string(message)), ("fita.dropped", .int(Int64(count))),
                ] + (config.release.map { [("release", .string($0))] } ?? [])),
            priority: FitaLogLevel.warn.rawValue
        )
    }

    private func base(_ level: FitaLogLevel, _ message: String, _ origin: String?) -> [(String, JSON)] {
        var fields: [(String, JSON)] = [
            ("service", .string(config.service)), ("env", .string(config.env)), ("dt", .date(now())),
            ("level", .string(level.name)), ("message", .string(message)),
        ]
        if let release = config.release { fields.append(("release", .string(release))) }
        let (person, screen, variants) = scope.withLock { ($0.person?.id, $0.screen, $0.variantFields) }
        if let person { fields.append(("user_id", .string(person))) }
        if let screen { fields.append(("screen", .string(screen))) }
        fields += variants
        if let origin { fields.append(("logger", .string(origin))) }
        return fields
    }
}
