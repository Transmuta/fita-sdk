import Foundation

/// The device and the visit, kept in `visit.json`. Only with consent: without it, the ids last while the app is
/// open and do not touch the disk.
struct Visit {
    /// After 30 min idle, a new visit starts.
    private static let idle: TimeInterval = 30 * 60
    private static let saveEvery: TimeInterval = 30

    let scope: Locked<Scope>
    let disk: Disk
    let now: @Sendable () -> Date
    private let file: URL
    private let listener = Locked<(@Sendable () -> Void)?>(nil)

    init(config: Config, scope: Locked<Scope>, disk: Disk, now: @escaping @Sendable () -> Date) {
        self.scope = scope
        self.disk = disk
        self.now = now
        file = config.directory.appendingPathComponent("visit.json")
    }

    /// Brings back the device and the visit from the last launch, or writes the new ones.
    func load() {
        guard scope.withLock({ $0.consent == .granted }) else { return }
        let now = now()
        let saved = JSONFile.read(file)
        scope.withLock { scope in
            if let visitor = saved?["visitor"]?.string, Ids.isRandom(visitor) { scope.visitorId = visitor }
            if let session = saved?["session"]?.string, let last = saved?["last"]?.number,
                // one from the future (the clock moved back) would never end
                (0...Visit.idle).contains(now.timeIntervalSince1970 - last)
            {
                scope.sessionId = session
                scope.sessionStarted = Date(timeIntervalSince1970: saved?["started"]?.number ?? now.timeIntervalSince1970)
            } else {
                scope.sessionStarted = now
            }
            scope.lastActivity = now
        }
        save(force: true)
    }

    /// Writes the device and the visit, at most every 30 s (or right away, with `force`).
    func save(force: Bool = false) {
        let now = now()
        let state = scope.withLock { scope -> JSON? in
            guard scope.consent == .granted, force || now.timeIntervalSince(scope.lastSaved) >= Visit.saveEvery else { return nil }
            scope.lastSaved = now
            return .object([
                ("visitor", .string(scope.visitorId)), ("session", .string(scope.sessionId)),
                ("started", .double(scope.sessionStarted.timeIntervalSince1970)),
                ("last", .double(scope.lastActivity.timeIntervalSince1970)),
            ])
        }
        if let state { disk.write(state, to: file) }
    }

    /// Hears that another visit began.
    func onNew(_ began: @escaping @Sendable () -> Void) {
        listener.withLock { $0 = began }
    }

    /// One more activity of the user.
    func touch() {
        let now = now()
        let isNew = scope.withLock { scope in
            defer { scope.lastActivity = now }
            guard now.timeIntervalSince(scope.lastActivity) > Visit.idle else { return false }
            scope.sessionId = Ids.random()
            scope.sessionStarted = now
            return true
        }
        save()
        if isNew { listener.withLock { $0 }?() }
    }

    func forget() {
        disk.remove(file)
    }
}
