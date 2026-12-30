import Foundation

/// What Fita wants from the app besides logs, errors and events: the device traces and the session recording (`GET
/// /v1/app?key=<public>`), chosen there without a new version of the app in the store. The answer is good for 5 minutes,
/// also across launches; past that, the next span or the app coming back to the screen asks again, and the last answer of
/// this run applies meanwhile. Without any answer nothing is sent: the question is repeated in 1, 2, 4 s… up to 60 s.
///
/// Everything here runs in `queue`, the disk included, and so does whoever listens.
final class AppSettings: @unchecked Sendable {
    /// Whoever wants to know.
    struct Listener: Sendable {
        /// Whether the answer is still of use. Without consent, nobody asks.
        let isWanted: @Sendable () -> Bool
        /// Fita answered, now or up to 5 minutes ago in another launch.
        let answered: @Sendable (JSON) -> Void
        /// Fita refused the key, or does not know the question: no use asking again in this run.
        let refused: @Sendable () -> Void
    }

    /// What is read from the answer, and saved.
    private static let parts = ["traces", "replay"]
    private static let fresh: TimeInterval = 5 * 60
    private static let maxBackoff: TimeInterval = 60

    let queue = DispatchQueue(label: "sh.fita.app", qos: .utility)
    private let config: Config
    private let transport: Transport
    private let now: @Sendable () -> Date
    private let file: URL
    private var listeners: [Listener] = []
    /// The answer of this run.
    private var last: JSON?
    private var answeredAt: TimeInterval?
    private var hasRead = false
    /// Waiting for an answer, or to ask again.
    private var isBusy = false
    private var isStopped = false
    private var isRefused = false
    private var backoff: TimeInterval = 0

    init(config: Config, transport: Transport, now: @escaping @Sendable () -> Date) {
        self.config = config
        self.transport = transport
        self.now = now
        file = config.directory.appendingPathComponent("app.json")
    }

    /// A fraction from 0 to 1 in Fita's answer. What cannot be read counts as off.
    static func rate(_ value: JSON?) -> Double {
        guard let rate = value?.number, (0...1).contains(rate) else { return 0 }
        return rate
    }

    static func next(_ backoff: TimeInterval) -> TimeInterval {
        min(maxBackoff, backoff == 0 ? 1 : backoff * 2)
    }

    /// One more that wants to know. It gets the last answer now, if there is one, and asks otherwise.
    func listen(_ listener: Listener) {
        listeners.append(listener)
        if let last {
            listener.answered(last)
        } else if isRefused {
            listener.refused()
        }
        refresh()
    }

    /// Asks, unless the last answer is still good or a question is already on its way.
    func refresh() {
        if isStopped || isBusy || !isWanted || isFresh(answeredAt) { return }
        if !hasRead {
            hasRead = true
            if let saved = JSONFile.read(file), saved["key"]?.string == config.key.value, saved["host"]?.string == config.host,
                let at = saved["at"]?.number, isFresh(at)
            {
                tell(saved, at: at)
                return
            }
        }
        isBusy = true
        ask()
    }

    /// Nobody asks anymore. From any thread.
    func close() {
        queue.async { self.isStopped = true }
    }

    private var isWanted: Bool { listeners.contains { $0.isWanted() } }

    /// One from the future (the clock moved back) would never get old.
    private func isFresh(_ at: TimeInterval?) -> Bool {
        at.map { (0..<AppSettings.fresh).contains(now().timeIntervalSince1970 - $0) } ?? false
    }

    private func ask() {
        guard !isStopped, isWanted else {
            isBusy = false
            return
        }
        transport.send(config.get("/v1/app?key=\(config.key.value)")) { [weak self] result in
            guard let self else { return }
            queue.async { self.settle(result) }
        }
    }

    private func settle(_ result: SendResult) {
        if isStopped { return }
        switch result {
        case .retry(let after):
            backoff = AppSettings.next(backoff)
            queue.asyncAfter(deadline: .now() + max(backoff, after ?? 0)) { [weak self] in self?.ask() }
        case .refused:
            isBusy = false
            isStopped = true
            isRefused = true
            for listener in listeners { listener.refused() }
        case .ok(let data):
            isBusy = false
            backoff = 0
            let answer = JSON.parse(data)
            let at = now().timeIntervalSince1970
            // written like Fita's answer, so that both are read the same way
            let kept = AppSettings.parts.map { ($0, answer?[$0] ?? .object([])) }
            let head: [(String, JSON)] = [("key", .string(config.key.value)), ("host", .string(config.host)), ("at", .double(at))]
            JSONFile.write(.object(head + kept), to: file)
            tell(.object(kept), at: at)
        }
    }

    private func tell(_ answer: JSON, at: TimeInterval) {
        answeredAt = at
        last = answer
        for listener in listeners { listener.answered(answer) }
    }
}
