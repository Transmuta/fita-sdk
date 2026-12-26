import Foundation

/// Who is in the app now: the device (visitor), the visit, the user after `identify`, the screen, the consent and
/// the flags.
///
/// It is all behind a single lock (`Locked<Scope>`), and each part of the SDK takes what it needs at once: the user
/// and the answer to their flags do not mix with someone else's when `identify` comes from another thread in the
/// middle.
struct Scope {
    struct Person: Equatable {
        /// What an app with nobody signed in writes by accident, `"\(user?.id)"` included.
        private static let nobody: Set<String> = ["", "nil", "Optional(nil)", "null", "undefined", "NaN"]

        let id: String
        var email: String?
        var company: String?
        /// What flag rules by property read: a text, a number or a boolean each.
        var properties: [String: Property] = [:]

        /// `nil` for nobody: otherwise, everyone who did not sign in would be a single user called "nil".
        init?(id: String?, email: String? = nil, company: String? = nil, properties: [String: Any]? = nil) {
            guard let id, !Person.nobody.contains(id.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
            self.id = String(id.prefix(128))
            self.email = email
            self.company = company
            self.properties = (properties ?? [:]).compactMapValues { Property(JSON.from($0)) }
        }

        /// The properties as JSON, or `nil` without any; with `keep`, only the ones in it.
        func properties(keep: [String]? = nil) -> JSON? {
            let kept = properties.filter { keep?.contains($0.key) ?? true }.sorted { $0.key < $1.key }
            return kept.isEmpty ? nil : .object(kept.map { ($0.key, $0.value.json) })
        }
    }

    /// The value of a user's property. A list, an object, `nil` and a number that is not one are left out.
    enum Property: Equatable {
        case text(String)
        case number(Double)
        case flag(Bool)

        init?(_ json: JSON) {
            if case .string(let text) = json {
                self = .text(text)
            } else if case .bool(let flag) = json {
                self = .flag(flag)
            } else if let number = json.number, number.isFinite {
                self = .number(number)
            } else {
                return nil
            }
        }

        var json: JSON {
            switch self {
            case .text(let text): return .string(text)
            case .number(let number): return .double(number)
            case .flag(let flag): return .bool(flag)
            }
        }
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
        let shown = screen.map { [("screen", JSON.string($0))] } ?? []
        var fields: [(String, JSON)] = [
            ("env", .string(config.env)),
            ("tags", .object([("service", .string(config.service))] + shown + variantFields)),
            ("contexts", device.contexts),
        ]
        if let release = config.release { fields.append(("release", .string(release))) }
        if let person { fields.append(("user", .object([("id", .string(person.id))]))) }
        return .object(fields)
    }
}
