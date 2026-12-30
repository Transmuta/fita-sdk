import Foundation

/// The burst cap on logs (the `burst` option of `Fita.start`): within `period` seconds, at most `max` logs go out,
/// counting warnings and errors apart from the rest. What goes over is dropped, and one log of the SDK's own says how
/// many. `.off` turns it off.
public struct FitaBurst: Sendable, Equatable {
    /// How many logs go out within a period. Zero turns the cap off.
    public var max: Int
    /// How long a period is, in seconds. It starts with the first log after the previous one ended.
    public var period: TimeInterval

    /// Without any argument, the default: 10,000 logs per 5 s.
    public init(max: Int = 10_000, period: TimeInterval = 5) {
        self.max = max
        self.period = period
    }

    /// No cap.
    public static let off = FitaBurst(max: 0)

    var isValid: Bool { max >= 0 && period >= 0.001 && period.isFinite }
}

/// The count of `contract/burst.json`: a loop that logs without stopping spends the plan before anyone sees it. Logs at
/// warn and above count in a window of their own: a flood of info cannot bury them.
struct Burst {
    private struct Window {
        var end: Date?
        var count = 0
        var dropped = 0
    }

    struct Verdict: Equatable {
        let keep: Bool
        /// How many the window before this log dropped, to say first.
        var summary = 0
    }

    let limits: FitaBurst
    private var low = Window()
    private var high = Window()

    init(_ limits: FitaBurst) {
        self.limits = limits
    }

    /// Whether the log written at `now` goes out. `high` is a log at warn or above.
    mutating func admit(_ now: Date, high isHigh: Bool) -> Verdict {
        if limits.max == 0 { return Verdict(keep: true) }
        return isHigh ? admit(now, &high) : admit(now, &low)
    }

    private func admit(_ now: Date, _ window: inout Window) -> Verdict {
        var summary = 0
        // the clock moved back also opens a new one: the old end may be days away
        if window.end.map({ now >= $0 || $0.timeIntervalSince(now) > limits.period }) ?? true {
            summary = window.dropped
            window = Window(end: now.addingTimeInterval(limits.period))
        }
        let keep = window.count < limits.max
        if keep { window.count += 1 } else { window.dropped += 1 }
        return Verdict(keep: keep, summary: summary)
    }

    /// How many were dropped and not said yet (at the flush). The window goes on, counting drops from zero.
    mutating func drain() -> Int {
        defer {
            low.dropped = 0
            high.dropped = 0
        }
        return low.dropped + high.dropped
    }
}
