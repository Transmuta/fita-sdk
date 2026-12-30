import Foundation

/// The device traces: what comes from the hooks (the app's start, the screens and the requests), what goes and how much.
///
/// What goes is decided at the end of each one: with consent, the ones drawn by the trace's id and, at any rate above
/// zero, the failed request. Until Fita says how much to send (`AppSettings`), the first ones wait in memory. Off in Fita,
/// which is the default, the hooks go away (`onChange`).
///
/// Whoever calls only takes the time: the cleaning, `beforeSend` and the sending stay in a background queue.
final class Tracing: @unchecked Sendable {
    /// Spans are in no hurry: they gather 5 s into a single request.
    static let interval: TimeInterval = 5
    /// What they keep on the device, on top of the 5 MB of the others.
    static let maxBuffer = 512 * 1024
    /// How many wait in memory for Fita's answer.
    private static let maxHeld = 30
    /// How many headers made for the app wait for their request.
    private static let maxGiven = 100

    private struct State {
        /// The fraction, from Fita; `nil` while it has not answered.
        var rate: Double?
        var isStopped = false
        var isBackground = false
        /// Goes up each time the app leaves the screen or comes back to it.
        var crossings = 0
    }

    private let scope: Locked<Scope>
    private let spans: LateLane
    private let outbox: Outbox
    private let guardian: Guard
    private let now: @Sendable () -> Date
    private let ticks: @Sendable () -> Double
    private let settings: AppSettings
    /// The one of the settings: what they say and what happens here are in order.
    private let queue: DispatchQueue
    private let state = Locked(State())
    private let listener = Locked<(@Sendable () -> Void)?>(nil)
    /// The ids of the headers made for the app (`Fita.traceparent(for:)`), until the request that takes each one.
    private let given = Locked<[SpanIds]>([])
    /// Only in the queue.
    private var held: [(SpanIds, DeviceSpan)] = []

    init(
        settings: AppSettings, scope: Locked<Scope>, spans: LateLane, outbox: Outbox, guardian: Guard,
        now: @escaping @Sendable () -> Date, ticks: @escaping @Sendable () -> Double
    ) {
        self.settings = settings
        queue = settings.queue
        self.scope = scope
        self.spans = spans
        self.outbox = outbox
        self.guardian = guardian
        self.now = now
        self.ticks = ticks
        spans.onOff { [weak self] in self?.turnOff() }
    }

    private var isConsented: Bool { scope.withLock { $0.consent == .granted } }
    private var isWanted: Bool { isConsented && !state.withLock { $0.isStopped } }

    /// Is what happens now worth measuring? Without consent, off, or with a rate of zero, no.
    var measures: Bool {
        isConsented && state.withLock { !$0.isStopped && $0.rate != 0 }
    }

    /// Hears each time `measures` may have changed, from any thread.
    func onChange(_ changed: @escaping @Sendable () -> Void) {
        listener.withLock { $0 = changed }
    }

    // MARK: - What the client calls

    func start() {
        let listener = AppSettings.Listener(
            isWanted: { [weak self] in self?.isWanted ?? false },
            answered: { [weak self] in self?.answered(AppSettings.rate($0["traces"]?["sample_rate"])) },
            refused: { [weak self] in self?.turnOff() })
        queue.async { self.settings.listen(listener) }
    }

    func consent(_ granted: Bool) {
        queue.async {
            if granted {
                self.settings.refresh()
            } else {
                self.held = []
                self.spans.clear()
            }
        }
        changed()
    }

    func backgrounded() {
        state.withLock { state in
            state.isBackground = true
            state.crossings += 1
        }
        queue.async { self.spans.opened?.persist() }
    }

    /// The app came back, or is on the screen again: iOS says it more than once.
    func foregrounded() {
        state.withLock { state in
            if state.isBackground { state.crossings += 1 }
            state.isBackground = false
        }
        queue.async { self.settings.refresh() }
    }

    /// The project does not take them, or Fita refused the question: off until the app opens again.
    func turnOff() {
        state.withLock { $0.isStopped = true }
        queue.async {
            self.held = []
            self.spans.clear()
        }
        changed()
    }

    /// Measures nothing more. What was not sent stays on the device.
    func close() {
        state.withLock { $0.isStopped = true }
        queue.async {
            self.held = []
        }
        changed()
    }

    /// Returns once what has already ended is in the send queue.
    func settle() async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }

    // MARK: - What happened

    /// A header for the app to put in a request by itself. `nil`: nobody measures it.
    func traceparent() -> String? {
        guard measures else { return nil }
        let ids = SpanIds()
        given.withLock { given in
            if given.count >= Tracing.maxGiven { given.removeFirst() }
            given.append(ids)
        }
        return ids.traceparent
    }

    /// A request is about to exist. `nil`: nobody measures it. With a header made here (`traceparent`), the span has its
    /// ids, once: another request with the same header, and one with a header of the app's own, get new ones.
    func request(_ method: String, _ url: URL, given header: String? = nil) -> Call? {
        guard measures else { return nil }
        let ids = header.flatMap { header in
            given.withLock { given in given.firstIndex { $0.traceparent == header }.map { given.remove(at: $0) } }
        }
        return Call(self, method: method.uppercased(), url: url, screen: scope.withLock { $0.screen }, ids: ids ?? SpanIds())
    }

    /// The app opened, or a screen had its first drawing. `from` is in `ticks`.
    func measured(_ what: Drawing.Measured) {
        switch what {
        case .start(let start): add(.start(start.kind), start: date(start.from), ms: start.ms)
        case .screen(let screen): add(.screen(screen.name), start: date(screen.from), ms: screen.ms)
        }
    }

    /// The device's time at that moment.
    private func date(_ moment: Double) -> Double { now().timeIntervalSince1970 * 1000 - (ticks() - moment) }

    private func add(_ what: DeviceSpan.Happened, start: Double, ms: Double, ids: SpanIds? = nil) {
        guard measures else { return }
        let session = scope.withLock { $0.sessionId }
        queue.async {
            self.guardian.run {
                // the consent may have been withdrawn while this waited
                guard self.measures, let span = DeviceSpan(what, start: start, ms: ms, session: session) else { return }
                self.finish(ids ?? SpanIds(), span)
            }
        }
    }

    // MARK: - What goes

    private func answered(_ rate: Double) {
        guard
            state.withLock({ state in
                if !state.isStopped { state.rate = rate }
                return !state.isStopped
            })
        else { return }
        if rate > 0, isConsented { spans.open() } else { spans.clear() }
        let waiting = held
        held = []
        guardian.run { for (ids, span) in waiting { finish(ids, span) } }
        changed()
    }

    private func finish(_ ids: SpanIds, _ span: DeviceSpan) {
        guard let rate = state.withLock({ $0.rate }) else {
            if held.count < Tracing.maxHeld { held.append((ids, span)) }
            return
        }
        guard rate > 0, span.failed || Ids.sampled(ids.trace, rate: rate) else { return }
        // opened already, unless the consent was withdrawn and given again
        spans.open()
        outbox.put(.span, span.data, priority: span.failed ? 3 : 1) { span.otlp($0, ids).text }
        // an answer past its 5 minutes is asked for again
        settings.refresh()
    }

    private func changed() {
        listener.withLock { $0 }?()
    }

    // MARK: - The request

    /// A request of the app's: the ids it takes to the server, and how long it took.
    final class Call: Sendable {
        private struct Began {
            let start: Double
            let from: Double
            let crossings: Int
        }

        private enum Stage {
            case waiting
            case going(Began)
            case over
        }

        private let tracing: Tracing
        private let method: String
        private let url: URL
        private let screen: String?
        private let ids: SpanIds
        private let stage = Locked(Stage.waiting)

        fileprivate init(_ tracing: Tracing, method: String, url: URL, screen: String?, ids: SpanIds) {
            self.ids = ids
            self.tracing = tracing
            self.method = method
            self.url = url
            self.screen = screen
        }

        var traceparent: String { ids.traceparent }

        /// It went out: the app may create a request long before that. Only the first time counts.
        func began() {
            let began = Began(
                start: tracing.now().timeIntervalSince1970 * 1000, from: tracing.ticks(),
                crossings: tracing.state.withLock { $0.crossings })
            stage.withLock { if case .waiting = $0 { $0 = .going(began) } }
        }

        /// What the task says of itself, each time its state changes. Only an end that is sure counts: with an error, or
        /// with the status of the answer.
        func changed(to state: TaskState, status: Int?, error: Error?) {
            switch state {
            case .running: began()
            // the app stopped it in the middle: the time would count the pause
            case .suspended: forget()
            case .canceling: ended(status: 0, failure: .abort)
            case .completed:
                // a connection that drops in the middle of the answer has both
                if let error {
                    ended(status: 0, failure: RequestFailure(error))
                } else if let status {
                    ended(status: status)
                } else {
                    forget()
                }
            }
        }

        private func forget() { stage.withLock { $0 = .over } }

        /// The answer, or why there was none. Only the first end counts, and one that never went out has none.
        func ended(status: Int, failure: RequestFailure? = nil) {
            let stage = stage.withLock { stage in
                defer { stage = .over }
                return stage
            }
            guard case .going(let began) = stage else { return }
            // iOS suspends an app that is not on the screen: the time would count while it was stopped, and the connection
            // drops because of it
            guard began.crossings == tracing.state.withLock({ $0.crossings }) else { return }
            tracing.add(
                .request(method: method, url: url.absoluteString, screen: screen, status: failure == nil ? status : 0, failure: failure),
                start: began.start, ms: tracing.ticks() - began.from, ids: ids)
        }
    }
}
