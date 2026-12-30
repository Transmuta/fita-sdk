import FitaCrash

/// What some work costs the device, in milliseconds of processor, added up from every queue that does a part of it.
package final class Meter: Sendable {
    private let spent = Locked(0.0)

    package init() {}

    /// Milliseconds of processor the current thread has used.
    package static func now() -> Double { fita_thread_ms() }

    /// Milliseconds of a clock that never goes back.
    package static func clock() -> Double { fita_ticks() }

    /// Counts what `work` takes. The system's own threads (the network's) are not in it.
    package func measure<T>(_ work: () -> T) -> T {
        let from = Meter.now()
        defer { add(Meter.now() - from) }
        return work()
    }

    package func add(_ milliseconds: Double) {
        spent.withLock { $0 += milliseconds }
    }

    /// What was spent since the last time somebody took it.
    package func take() -> Double {
        spent.withLock { spent in
            defer { spent = 0 }
            return spent
        }
    }
}
