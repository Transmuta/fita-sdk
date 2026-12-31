import FitaCrash
import Foundation

/// The client behind `Fita`: turns the SDK on and off, and hands each call to the part that does it. The public
/// calls answer right away; the network and the disk stay in the background queues.
///
/// The rules here:
///   - **it never takes the app down.** No call throws; the internal warning goes to the console once a
///     minute per topic, with `[fita]` in front (`Guard`);
///   - **the secret key is rejected**: it gives access to the project's data, and the app goes to anyone's
///     device (`Config`);
///   - **consent:** with `.pending`, nothing from Analytics goes out or is kept, and the device gets no id,
///     until `Fita.consent(true)`. Errors and logs always go out;
///   - **everything goes through redaction**, after `beforeSend` (`Outbox`).
final class Client: @unchecked Sendable {
    /// What the tests replace: the network, the console, the clock, the environment and the device.
    struct Dependencies {
        var transport: Transport = URLSessionTransport()
        var console: @Sendable (String) -> Void = { line in FileHandle.standardError.write(Data((line + "\n").utf8)) }
        var now: @Sendable () -> Date = { Date() }
        /// Milliseconds of a clock that never goes back, for how long things take.
        var ticks: @Sendable () -> Double = { fita_ticks() }
        var environment: [String: String] = ProcessInfo.processInfo.environment
        var device: Device = .current()
        /// Turns on what belongs to the platform (screens, the app's launch, the app hang watchdog).
        var platform: Bool = true
        /// Whether the device is on Wi-Fi, or on a cable. When it cannot be told, it is not.
        var onWifi: @Sendable () -> Bool = {
            #if canImport(Network)
            return Wifi.shared.isOn
            #else
            return false
            #endif
        }
    }

    /// The parts, built in `start`.
    private struct Parts {
        let config: Config
        let scope: Locked<Scope>
        let disk: Disk
        let lanes: Lanes
        let visit: Visit
        let flags: Flags
        let logs: Logs
        let analytics: Analytics
        let capture: Capture
        let settings: AppSettings
        let replays: Replays
        /// `nil` when they never will be on: off in the code, in `development` or in the `FitaBridge` mode.
        let tracing: Tracing?

        init(_ config: Config, _ o: FitaOptions, _ deps: Dependencies, _ guardian: Guard) {
            let now = deps.now
            let scope = Locked(Scope(consent: config.hybrid ? .pending : o.consent, now: now()))
            let disk = Disk()
            let os = deps.device.tracesName
            let lanes = Lanes(
                config: config, transport: deps.transport, guardian: guardian, now: now, os: os, onWifi: deps.onWifi)
            let settings = AppSettings(config: config, transport: deps.transport, now: now)
            let replays = Replays(
                config: config, scope: scope, disk: disk, lanes: lanes, settings: settings, guardian: guardian, os: os)
            let outbox = Outbox(config: config, lanes: lanes, guardian: guardian)
            let visit = Visit(config: config, scope: scope, disk: disk, now: now)
            self.config = config
            self.scope = scope
            self.disk = disk
            self.lanes = lanes
            self.visit = visit
            self.settings = settings
            self.replays = replays
            visit.onNew { replays.changed() }
            flags = Flags(config: config, scope: scope, disk: disk, transport: deps.transport, guardian: guardian, now: now)
            logs = Logs(
                config: config, scope: scope, outbox: outbox, guardian: guardian, burst: Locked(Burst(config.burst)), now: now)
            analytics = Analytics(config: config, scope: scope, visit: visit, outbox: outbox, now: now)
            capture = Capture(
                config: config, device: deps.device, scope: scope, disk: disk, outbox: outbox,
                crash: o.captureCrashes ? CrashStore(folder: config.directory) : nil, now: now,
                failed: { replays.failed($0) }
            )
            tracing =
                config.traces
                ? Tracing(
                    settings: settings, scope: scope, spans: lanes.spans, outbox: outbox, guardian: guardian, now: now,
                    ticks: deps.ticks) : nil
        }
    }

    static let version = "0.2.0"
    static let sdk = JSON.object([("name", .string("fita-sh.ios")), ("version", .string(version))])
    static let userAgent = "fita-sh-ios/\(version)"
    static let shared = Client()

    let deps: Dependencies
    private let guardian: Guard
    private let lock = NSLock()
    // they stay after `close`: the flags answer with the last answer, and what was not sent is in the queues
    private var parts: Parts?
    private var closed = false
    /// `start` ran, or a call before it was already said.
    private var asked = false
    private var watchdog: HangWatchdog?
    private var cleanups: [() -> Void] = []

    init(_ deps: Dependencies = Dependencies()) {
        self.deps = deps
        guardian = Guard(console: deps.console, now: deps.now)
    }

    /// The parts, on or already off. `nil` before `start`.
    private var started: Parts? {
        lock.lock()
        defer { lock.unlock() }
        return parts
    }

    /// The parts, while the SDK is on.
    private var live: Parts? {
        lock.lock()
        defer { lock.unlock() }
        return closed ? nil : parts
    }

    /// The parts, for a call of the app's: before `start`, it says once that what came is lost.
    private func live(for call: String) -> Parts? {
        lock.lock()
        let parts = self.parts
        let isOn = !closed
        let isEarly = !asked
        asked = true
        lock.unlock()
        if isEarly { sayEarly(call) }
        return isOn ? parts : nil
    }

    private func sayEarly(_ call: String) {
        guardian.warn(
            "early",
            "\(call) was used before Fita.start: until it runs, nothing is sent and flags answer the fallback. Call Fita.start first, when the app starts."
        )
    }

    // MARK: - Turning on

    func start(key rawKey: String?, options o: FitaOptions) {
        guardian.run {
            if started != nil {
                guardian.warn("start:twice", "Fita.start was called again; the first configuration stays.")
                return
            }
            lock.lock()
            asked = true
            lock.unlock()
            let config = Config.resolve(
                key: rawKey, options: o, environment: deps.environment, device: deps.device, warn: guardian.warn)
            switch config {
            case .failure(let refusal): explain(refusal)
            case .success(let config): start(config, o)
            }
        }
    }

    private func explain(_ refusal: Config.Refusal) {
        switch refusal {
        case .disabled: break
        case .key(let problem):
            guardian.warn("start:key", "\(problem): the SDK stays off. Use the project's public key (fita_br_pub_…).")
        case .secretKey:
            // without the limit of once a minute: the key has already leaked to whoever has the app
            guardian.say(
                "the SECRET key is in the app, in plain sight of anyone who downloads the app: the SDK stays off. Replace it with the public key and rotate the secret one in the project settings."
            )
        case .host:
            guardian.warn("start:host", "the host must use HTTPS (HTTP only for localhost). The SDK stays off.")
        }
    }

    private func start(_ config: Config, _ o: FitaOptions) {
        let parts = Parts(config, o, deps, guardian)
        lock.lock()
        self.parts = parts
        lock.unlock()

        // before installing the hook, which empties the crash file: with nowhere to write, the previous one stays, and
        // the hook, which would have nowhere either, does not turn on
        let stored = parts.capture.sendPreviousCrash()
        parts.lanes.start()
        parts.visit.load()
        if stored, let crash = parts.capture.crash {
            crash.install()
            parts.capture.saveScope()
        }
        if !config.hybrid { parts.flags.load() }
        parts.tracing?.start()
        if deps.platform { installPlatform(o) }
    }

    // MARK: - Logs and errors

    func log(_ level: FitaLogLevel, _ message: String, _ fields: [String: Any]?, origin: String? = nil) {
        guardian.run {
            live(for: origin.map { "the logger \"\($0)\"" } ?? "Fita.\(level.name)")?.logs.put(level, message, fields, origin: origin)
        }
    }

    /// `skip` counts the frames from here to the app's call: changing the path between the two changes the number.
    func captureError(_ error: Error?, _ fields: [String: Any]?, skip: Int = 3) -> String? {
        guardian.run(nil) {
            let stack = ErrorReport.currentStack(skip: skip)
            return live(for: "Fita.captureError")?.capture.error(error, fields, stack: stack)
        }
    }

    func captureHang(duration: TimeInterval, stack: [UInt]) {
        guardian.run { live?.capture.hang(duration: duration, stack: stack) }
    }

    /// The exception nobody handled: the Objective-C hook calls here, and the app dies right after. It also applies
    /// after `close`, because the hook has no way to leave.
    func recordUncaught(type: String, value: String, addresses: [UInt]) {
        started?.capture.crash?.recordUncaught(type: type, value: value, addresses: addresses, now: deps.now())
        live?.replays.crashed(type: type, value: value)
    }

    // MARK: - The flags

    private func decide(_ name: String, _ call: String) -> Flags.Answer? {
        // turned off, the flags still answer
        guard let parts = live(for: call) ?? started, let decision = parts.flags.decide(name) else { return nil }
        if decision.expose { parts.analytics.exposure(name, decision.answer.variant) }
        if decision.changed { parts.capture.saveScope() }
        return decision.answer
    }

    func flag(_ name: String, fallback: Bool) -> Bool {
        guardian.run(fallback) {
            decide(name, "Fita.flag").map { $0.variant == "on" } ?? fallback
        }
    }

    func variant(_ name: String, fallback: String) -> String {
        guardian.run(fallback) {
            decide(name, "Fita.variant").map { $0.value.isEmpty ? $0.variant : $0.value } ?? fallback
        }
    }

    func ready(timeout: TimeInterval) async -> Bool {
        await started?.flags.ready(timeout: timeout) ?? false
    }

    // MARK: - The user, the events and the screens

    func identify(_ id: String?, email: String? = nil, company: String? = nil, properties: [String: Any]? = nil) {
        guardian.run {
            guard let parts = live(for: "Fita.identify"),
                let person = Scope.Person(id: id, email: email, company: company, properties: properties)
            else { return }
            let changed = parts.scope.withLock { scope in
                // the same user with another plan may get other flags
                let changed = scope.person != person
                scope.person = person
                if changed { scope.flags.personChanged() }
                return changed
            }
            parts.analytics.identify(person)
            if changed {
                parts.flags.load()
                parts.capture.saveScope()
            }
        }
    }

    func track(_ event: String, _ properties: [String: Any]?) {
        guardian.run {
            guard !event.isEmpty else { return }
            live(for: "Fita.track")?.analytics.track(event, properties.map(JSON.from) ?? .object([]))
        }
    }

    /// The screen viewed: the `UIViewController` by itself, SwiftUI's `.fitaScreen`, or the app through the call.
    func screen(_ name: String) {
        guardian.run {
            guard let parts = live(for: "Fita.screen") else { return }
            parts.analytics.screen(name)
            parts.replays.screen()
            // the crash carries the screen it happened on
            parts.capture.saveScope()
        }
    }

    /// The screen's name taken from a class (`Screen.name`), for the UIKit hooks.
    static func screenName(fromClass name: String) -> String {
        Screen.name(fromClass: name)
    }

    /// From the outer SDK, in the `FitaBridge` mode: the user, the variants they saw and the screen, for the
    /// crash to carry, without sending any event.
    func scope(userId: String?, flags seen: [String: String], screen current: String?) {
        guardian.run {
            guard let parts = live else { return }
            parts.scope.withLock { scope in
                scope.person = Scope.Person(id: userId)
                scope.consulted = seen
                scope.screen = current.flatMap { $0.isEmpty ? nil : String($0.prefix(300)) }
            }
            parts.replays.screen()
            parts.capture.saveScope()
        }
    }

    func appOpened(cold: Bool, startMillis: Int?) {
        guardian.run { live?.analytics.appOpened(cold: cold, startMillis: startMillis) }
    }

    func consent(_ granted: Bool) {
        guardian.run {
            guard let parts = live, !parts.config.hybrid else { return }
            let (before, screen) = parts.scope.withLock { scope in
                defer { scope.consent = granted ? .granted : .pending }
                return (scope.consent, scope.screen)
            }
            parts.tracing?.consent(granted)
            if !granted {
                parts.visit.forget()
                parts.flags.forget()
                parts.replays.withdraw()
            } else if before == .pending {
                parts.visit.load()
                parts.replays.foregrounded()
                // the current screen was viewed before the answer, and has not counted yet
                if let screen { parts.analytics.pageview(screen) }
            }
        }
    }

    /// The `traceparent` for a request of the app's, if the address is among the targets (and is not Fita).
    func traceparent(for url: URL) -> String? {
        guard let config = live?.config, !isFita(url, config) else { return nil }
        guard config.targets.match(url) else { return nil }
        return live?.tracing?.traceparent() ?? Ids.traceparent()
    }

    private func isFita(_ url: URL, _ config: Config) -> Bool {
        Targets.begins(url.absoluteString, with: config.host.lowercased())
    }

    // MARK: - The device traces

    /// Whether the app's requests have to be seen: there is a target for the `traceparent`, or they are being measured.
    var watchesRequests: Bool {
        guard let parts = live else { return false }
        return !parts.config.targets.isEmpty || measuresTraces
    }

    var measuresTraces: Bool { live?.tracing?.measures ?? false }

    /// A request the app is about to make: the `traceparent` it takes, only to a target, and who measures it. The one it
    /// already has (`given`) stays.
    func request(_ method: String, _ url: URL, given: String? = nil) -> (traceparent: String?, call: Tracing.Call?) {
        guard let parts = live, !isFita(url, parts.config) else { return (nil, nil) }
        let call = parts.tracing?.request(method, url, given: given)
        guard given == nil, parts.config.targets.match(url) else { return (nil, call) }
        return (call?.traceparent ?? Ids.traceparent(), call)
    }

    func measured(_ what: Drawing.Measured) {
        live?.tracing?.measured(what)
    }

    /// The app is on the screen again.
    func foregrounded() {
        live?.tracing?.foregrounded()
        live?.replays.foregrounded()
    }

    // MARK: - The session recording

    /// Whoever takes the pictures. `false`: the SDK is off, or nobody would send them.
    func onReplay(_ make: (any ReplayLink) -> any ReplayListener) -> Bool {
        live?.replays.listen(make) ?? false
    }

    /// The visit of the outer SDK, in the `FitaBridge` mode.
    func visit(_ visitor: String?, session: String, startedAt: Double) {
        guardian.run { live?.replays.outer(visitor: visitor, session: session, startedAt: startedAt) }
    }

    /// An error of the outer SDK's.
    func failed(_ message: String, where place: String) {
        guardian.run { live?.replays.failedOutside(message, where: place) }
    }

    // MARK: - Sending and turning off

    func flush(timeout: TimeInterval) async -> Bool {
        guard let parts = started else { return true }
        sayDropped(parts)
        await parts.tracing?.settle()
        return await parts.lanes.flush(timeout: timeout)
    }

    private func sayDropped(_ parts: Parts) {
        guardian.run { parts.logs.sayDropped() }
    }

    /// The app going to the background: writes to disk what is in memory, because iOS can close it there.
    func backgrounded() {
        if let parts = live { sayDropped(parts) }
        live?.replays.backgrounded()
        started?.lanes.persist()
        started?.tracing?.backgrounded()
        live?.visit.save(force: true)
    }

    func close(timeout: TimeInterval) async -> Bool {
        guard let parts = beginClose() else { return true }
        parts.replays.close()
        sayDropped(parts)
        await parts.tracing?.settle()
        let done = await parts.lanes.flush(timeout: timeout)
        finishClose(parts)
        return done
    }

    /// Stops the hooks and the watchdog; `nil` if it was already off.
    private func beginClose() -> Parts? {
        guard let parts = live else { return nil }
        lock.lock()
        let hooks = cleanups
        cleanups = []
        let dog = watchdog
        watchdog = nil
        lock.unlock()
        dog?.stop()
        for cleanup in hooks { cleanup() }
        return parts
    }

    private func finishClose(_ parts: Parts) {
        lock.lock()
        closed = true
        lock.unlock()
        parts.flags.close()
        parts.tracing?.close()
        parts.settings.close()
        parts.capture.crash?.uninstall()
        parts.lanes.close()
        parts.disk.sync()
    }

    // MARK: - The platform

    private func installPlatform(_ o: FitaOptions) {
        // the hooks come and go with what Fita and the user say, which may be now
        let screens = o.screens
        let follow: @Sendable () -> Void = { [weak self] in self?.followTraces(screens: screens) }
        live?.tracing?.onChange(follow)
        #if canImport(ObjectiveC)
        if o.captureCrashes { ExceptionHook.install(self) }
        #endif
        #if canImport(UIKit) && !os(watchOS)
        let cleanup = AppHooks.install(self, options: o)
        lock.lock()
        cleanups.append(cleanup)
        lock.unlock()
        if o.captureHangs {
            let dog = HangWatchdog(threshold: o.hangThreshold) { [weak self] duration, stack in
                self?.captureHang(duration: duration, stack: stack)
            }
            lock.lock()
            watchdog = dog
            lock.unlock()
            dog.start()
        }
        #endif
        follow()
    }

    private func followTraces(screens: Bool) {
        #if canImport(ObjectiveC)
        NetworkHook.follow(self)
        #endif
        #if canImport(UIKit) && !os(watchOS)
        DrawingHooks.follow(self, screens: screens)
        #endif
    }

    // MARK: - For the tests

    func waitIdle() {
        started?.settings.queue.sync {}
        started?.lanes.sync()
        started?.disk.sync()
    }

    var currentVisitor: String? {
        started?.scope.withLock { $0.visitorId }
    }
}
