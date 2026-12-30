import Foundation

/// The way out for all of the app's data: `beforeSend`, then redaction, then the queue. There is no other path,
/// and so nothing goes out without redaction.
struct Outbox {
    let config: Config
    let lanes: Lanes
    let guardian: Guard

    /// `false` if `beforeSend` held the data. `body` builds the text that goes into the queue.
    @discardableResult
    func put(_ kind: FitaItem.Kind, _ data: JSON, priority: Int, body: (JSON) -> String = \.text) -> Bool {
        guard let ready = prepare(kind, data) else { return false }
        if !isDry(kind, ready) { lanes.lane(kind)?.push(body(ready), priority: priority) }
        return true
    }

    /// Like `put`, but only returns with the data written to the device. `false` if it could not be written; what does
    /// not go to the queue (`beforeSend` held it, or it is `development`) has nothing to write, and counts as done.
    func store(_ kind: FitaItem.Kind, _ data: JSON, priority: Int, body: (JSON) -> String) -> Bool {
        guard let ready = prepare(kind, data), !isDry(kind, ready) else { return true }
        return lanes.lane(kind)?.store(body(ready), priority: priority) ?? true
    }

    /// In `development`, the data stops at the console.
    private func isDry(_ kind: FitaItem.Kind, _ ready: JSON) -> Bool {
        if config.dryRun { guardian.say("\(kind.label) (development, not sent): \(ready.text)") }
        return config.dryRun
    }

    private func prepare(_ kind: FitaItem.Kind, _ data: JSON) -> JSON? {
        var current = data
        if let beforeSend = config.beforeSend {
            guard let changed = beforeSend(FitaItem(kind: kind, data: data.toAny() as? [String: Any] ?? [:])) else { return nil }
            current = JSON.from(changed.data, first: Redact.isLogField)
        }
        guard case .object = current else { return nil }
        return config.redact.cleanItem(type: kind.rawValue, current)
    }
}

extension FitaItem.Kind {
    fileprivate var label: String {
        switch self {
        case .log: return "log"
        case .error: return "error"
        case .event: return "event"
        case .span: return "span"
        }
    }
}
