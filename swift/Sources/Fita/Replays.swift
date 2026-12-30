import Foundation

/// Whoever takes the pictures of the session recording (`FitaReplay`). Called from any thread; none may take long.
package protocol ReplayListener: AnyObject, Sendable {
    /// The visit, and what Fita wants of it (`replay` in `GET /v1/app`). Without a visitor nothing may be recorded, not even
    /// in memory, and what there is must go.
    func visit(_ visitor: String?, session: String, startedAt: Int64, wanted: JSON)
    /// The screen in front, with its name as it goes to Fita; empty before the first one.
    func screen(_ path: String)
    /// An error that is on its way to Fita. With `isLast`, the app is about to close: all has to be in the queue when this
    /// returns.
    func error(_ message: String, where place: String, isLast: Bool)
    /// The app left the screen: all has to be in the queue when this returns.
    func backgrounded()
    /// The SDK was turned off.
    func closed()
}

/// What the recording asks of the SDK.
package protocol ReplayLink: AnyObject, Sendable {
    /// The id of the user, or an empty text.
    var personId: String { get }
    var env: String { get }
    /// The system: `iOS` or `iPadOS`.
    var os: String { get }
    /// The processor that sending takes; the recording adds its own.
    var meter: Meter { get }
    /// There will be something to send. `wifiOnly`: it waits on the device until there is Wi-Fi.
    func open(wifiOnly: Bool)
    /// A chunk, in the format it is sent in.
    func send(_ chunk: JSON)
    /// Returns once what was sent is written on the device.
    func settle()
    /// What `save` kept, also in another launch.
    func saved() -> JSON?
    func save(_ state: JSON)
    /// A warning on the console, at most one a minute for each topic.
    func warn(_ topic: String, _ message: String)
}

/// The core's side of the session recording: which visit it is, what Fita wants of it, and the queue of what is ready to
/// go. Whoever takes the pictures is the product `FitaReplay`, through `FitaBridge.onReplay`; without it, nothing here does
/// anything.
final class Replays: ReplayLink, @unchecked Sendable {
    /// The visit of the outer SDK, in the `FitaBridge` mode: this one has none of its own.
    private struct Outer {
        let visitor: String
        let session: String
        let startedAt: Int64
    }

    private struct State {
        var listener: (any ReplayListener)?
        /// `nil`: Fita did not answer yet.
        var wanted: JSON?
        var outer: Outer?
        /// Nothing else is recorded in this run.
        var isOver = false
    }

    private static let maxMessage = 500
    private static let maxPlace = 300

    let os: String
    private let config: Config
    private let scope: Locked<Scope>
    private let disk: Disk
    private let lanes: Lanes
    private let settings: AppSettings
    private let guardian: Guard
    /// The numbers of the visit's chunks, for the app that closes and opens in the same visit.
    private let file: URL
    private let state = Locked(State())

    init(config: Config, scope: Locked<Scope>, disk: Disk, lanes: Lanes, settings: AppSettings, guardian: Guard, os: String) {
        self.config = config
        self.scope = scope
        self.disk = disk
        self.lanes = lanes
        self.settings = settings
        self.guardian = guardian
        self.os = os
        file = config.directory.appendingPathComponent("recording.json")
        lanes.replays.onOff { [weak self] in self?.turnOff() }
    }

    /// Someone will take the pictures. `false`: nobody would send them.
    func listen(_ make: (any ReplayLink) -> any ReplayListener) -> Bool {
        if config.dryRun {
            guardian.warn("replay:development", "in development nothing is sent, and so nothing is recorded.")
            return false
        }
        if state.withLock({ $0.listener != nil || $0.isOver }) { return false }
        let listener = make(self)
        state.withLock { $0.listener = listener }
        screen()
        let waiting = AppSettings.Listener(
            isWanted: { [weak self] in self?.isWanted ?? false }, answered: { [weak self] in self?.answered($0) },
            refused: { [weak self] in self?.turnOff() })
        settings.queue.async { self.settings.listen(waiting) }
        return true
    }

    private var listener: (any ReplayListener)? { state.withLock { $0.listener } }

    private var hasConsent: Bool {
        config.hybrid ? state.withLock { $0.outer != nil } : scope.withLock { $0.consent == .granted }
    }

    private var isWanted: Bool { hasConsent && state.withLock { $0.listener != nil && !$0.isOver } }

    private func answered(_ answer: JSON) {
        state.withLock { $0.wanted = answer["replay"] ?? .object([]) }
        changed()
    }

    // MARK: - What the client says

    /// The visit, the consent or what Fita wants may have changed.
    func changed() {
        let state = state.withLock { $0 }
        guard let listener = state.listener else { return }
        guard hasConsent, !state.isOver, let wanted = state.wanted else {
            return listener.visit(nil, session: "", startedAt: 0, wanted: .object([]))
        }
        if let outer = state.outer {
            return listener.visit(outer.visitor, session: outer.session, startedAt: outer.startedAt, wanted: wanted)
        }
        let (visitor, session, started) = scope.withLock { ($0.visitorId, $0.sessionId, $0.sessionStarted) }
        listener.visit(visitor, session: session, startedAt: Int64(started.timeIntervalSince1970 * 1000), wanted: wanted)
    }

    /// The visit of the outer SDK; `nil` without consent.
    func outer(visitor: String?, session: String, startedAt: Double) {
        guard config.hybrid else { return }
        let outer = visitor.flatMap { visitor -> Outer? in
            guard !visitor.isEmpty, !session.isEmpty, startedAt > 0, startedAt < 1e14 else { return nil }
            return Outer(visitor: visitor, session: session, startedAt: Int64(startedAt))
        }
        state.withLock { $0.outer = outer }
        if outer == nil {
            withdraw()
        } else {
            settings.queue.async { self.settings.refresh() }
            changed()
        }
    }

    func screen() {
        listener?.screen(Screen.template(scope.withLock { $0.screen }))
    }

    /// An error that is on its way to Fita, already without what never leaves the app.
    func failed(_ event: JSON) {
        guard let listener, let error = event["exception"]?["values"]?.array?.last else { return }
        listener.error(Replays.message(error["type"]?.string ?? "", error["value"]?.string ?? ""), where: "", isLast: false)
    }

    /// One of the outer SDK's, which nobody here has cleaned.
    func failedOutside(_ message: String, where place: String) {
        listener?.error(clean(message), where: String(place.prefix(Replays.maxPlace)), isLast: false)
    }

    /// The exception nobody handled: the app dies right after this.
    func crashed(type: String, value: String) {
        listener?.error(clean(Replays.message(type, value)), where: "", isLast: true)
    }

    private static func message(_ type: String, _ value: String) -> String {
        String((value.isEmpty ? type : "\(type): \(value)").prefix(maxMessage))
    }

    private func clean(_ message: String) -> String {
        String((config.redact.clean(.string(message)).string ?? "").prefix(Replays.maxMessage))
    }

    func foregrounded() {
        if listener == nil { return }
        settings.queue.async { self.settings.refresh() }
        changed()
    }

    func backgrounded() {
        listener?.backgrounded()
    }

    /// The user withdrew consent: nothing stays, on the device or in memory.
    func withdraw() {
        changed()
        forget()
    }

    /// Fita does not take it: nothing else is recorded in this run, and what was waiting is deleted.
    private func turnOff() {
        state.withLock { $0.isOver = true }
        withdraw()
    }

    private func forget() {
        disk.remove(file)
        lanes.replays.clear()
    }

    /// It still sends what it has.
    func close() {
        let listener = state.withLock { state in
            defer { state.listener = nil }
            return state.listener
        }
        listener?.closed()
        state.withLock { $0.isOver = true }
    }

    // MARK: - What the recording asks

    var personId: String { scope.withLock { $0.person?.id ?? "" } }
    var env: String { config.env }
    var meter: Meter { lanes.replaysMeter }

    func open(wifiOnly: Bool) {
        lanes.replaysOnWifi.withLock { $0 = wifiOnly }
        lanes.replays.open()
    }

    private var mayKeep: Bool { hasConsent && !state.withLock { $0.isOver } }

    func send(_ chunk: JSON) {
        if mayKeep { lanes.replays.opened?.push(chunk.text, priority: 1) }
    }

    func settle() {
        lanes.replays.opened?.sync()
    }

    func saved() -> JSON? {
        disk.sync()
        return JSONFile.read(file)
    }

    func save(_ state: JSON) {
        if mayKeep { disk.write(state, to: file) }
    }

    func warn(_ topic: String, _ message: String) {
        guardian.warn("replay:\(topic)", message)
    }
}
