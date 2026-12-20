import Foundation

/// What protects the app from the SDK: the warning on the console, once a minute per topic and with `[fita]` in
/// front, and the "inside the SDK" mark on the thread.
final class Guard: Sendable {
    private static let insideKey = "sh.fita.inside"
    private static let quiet: TimeInterval = 60

    private let console: @Sendable (String) -> Void
    private let now: @Sendable () -> Date
    private let warnedAt = Locked<[String: Date]>([:])

    init(console: @escaping @Sendable (String) -> Void, now: @escaping @Sendable () -> Date) {
        self.console = console
        self.now = now
    }

    /// A warning on the console. The same topic stays quiet for a minute.
    func warn(_ topic: String, _ message: String) {
        let now = now()
        let speak = warnedAt.withLock { warned in
            if let last = warned[topic], now.timeIntervalSince(last) < Guard.quiet { return false }
            warned[topic] = now
            return true
        }
        if speak { say(message) }
    }

    /// A line on the console, without the limit of one per minute.
    func say(_ message: String) {
        console("[fita] \(message)")
    }

    /// Runs `body` marking the thread as "inside the SDK": whatever the app does from there (`beforeSend` calling
    /// `Fita.info`, a log handler) does not come back to the SDK, and gets the `fallback`.
    func run<T>(_ fallback: T, _ body: () -> T) -> T {
        let thread = Thread.current.threadDictionary
        if thread[Guard.insideKey] != nil { return fallback }
        thread[Guard.insideKey] = true
        defer { thread.removeObject(forKey: Guard.insideKey) }
        return body()
    }

    func run(_ body: () -> Void) {
        run((), body)
    }
}
