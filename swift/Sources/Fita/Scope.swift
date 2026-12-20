import Foundation

/// Who is in the app now: the device (visitor), the visit, the user after `identify`, the screen, the consent and
/// the flags.
///
/// It is all behind a single lock (`Locked<Scope>`), and each part of the SDK takes what it needs at once: the user
/// and the answer to their flags do not mix with someone else's when `identify` comes from another thread in the
/// middle.
struct Scope {
    struct Person {
        let id: String
        var email: String?
        var company: String?
    }

    var consent: FitaConsent
    var person: Person?
    var screen: String?

    var visitorId = Ids.random()
    var sessionId = Ids.random()
    var sessionStarted: Date
    var lastActivity: Date
    var lastSaved = Date.distantPast

    var flags = Flags.State()
    /// The variants the user saw: they go in every log and error of theirs.
    var consulted: [String: String] = [:]

    init(consent: FitaConsent, now: Date) {
        self.consent = consent
        sessionStarted = now
        lastActivity = now
    }

    /// Whose the flags are: the user or, before `identify`, the device.
    var subject: String { person?.id ?? visitorId }

    /// The variants as fields (`flag.<name>`).
    var variantFields: [(String, JSON)] {
        consulted.sorted { $0.key < $1.key }.map { ("flag.\($0.key)", .string($0.value)) }
    }

    /// What an error carries about who is in the app. It is also what stays in `scope.json`, for the crash to go out
    /// on the next launch with the user and the version from when it happened.
    func report(_ config: Config, _ device: Device) -> JSON {
        var fields: [(String, JSON)] = [
            ("env", .string(config.env)),
            ("tags", .object([("service", .string(config.service))] + variantFields)),
            ("contexts", device.contexts),
        ]
        if let release = config.release { fields.append(("release", .string(release))) }
        if let person { fields.append(("user", .object([("id", .string(person.id))]))) }
        return .object(fields)
    }
}
