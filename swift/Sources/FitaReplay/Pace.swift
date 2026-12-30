import Fita

/// How often to take a picture: one per second, and fewer when that weighs on the device. What it costs is measured here, on
/// this device and with this app's screens; past a limit, the recording stops by itself.
///
/// It is a budget. Everything the recording does counts: reading the views, drawing, encoding, writing and sending the
/// chunks, and also what came to nothing. The next picture waits until what was spent is paid.
final class Pace: Sendable {
    static let usual = 1000.0
    static let slowest = 6000.0
    private static let calm = 3000.0
    /// Of one core, 40 ms in each second: 4 points. Of the main thread, 4 ms of them.
    private static let share = 25.0
    private static let mainShare = 250.0
    /// The first ones, with the code still cold, say little.
    private static let enough = 5
    /// The fewest that have a middle one. Before that, the code is cold, and it would be the first screen that loses its touches.
    private static let few = 3

    /// What is still to be paid, in ms, and since when.
    private struct Debt {
        let share: Double
        var left = 0.0
        var at = 0.0

        /// Paid with time: a ms of work for each `share` of them.
        mutating func pay(_ now: Double) {
            left = max(0, left - max(0, now - at) / share)
            at = now
        }

        /// In how long there is none.
        var wait: Double { left * share }
    }

    private struct State {
        var whole = Debt(share: Pace.share)
        var main = Debt(share: Pace.mainShare)
        /// Of one picture, in the mean.
        var wholeMean = 0.0
        var mainMean = 0.0
        /// Of the main thread, the last ones.
        var lately: [Double] = []
        var pictures = 0
        /// In a row.
        var over = 0
        var isCalm = false
        var isPaused = false

        mutating func spend(main onMain: Double, other: Double, _ now: Double) {
            whole.pay(now)
            main.pay(now)
            // the thread may have waited for something else: one hiccup is not a minute without pictures
            whole.left = min(whole.left + onMain + other, 2 * Pace.slowest / Pace.share)
            main.left = min(main.left + onMain, 2 * Pace.slowest / Pace.mainShare)
        }
    }

    private let state = Locked(State())

    /// What one picture took, in ms: of the main thread, of the recording's queue, and all that was done besides
    /// (`other`: sending, above all). `now`, in ms of any clock that does not go back.
    func took(main: Double, work: Double, other: Double, at now: Double) {
        state.withLock { state in
            state.pictures += 1
            if state.pictures > 1 {
                let part = state.pictures < Pace.enough ? 1 / Double(state.pictures - 1) : 0.2
                let mainLimit = Pace.slowest / Pace.mainShare
                let limit = Pace.slowest / Pace.share
                // however long, one alone does not take the mean past the limit
                state.lately = state.lately.suffix(Pace.enough - 1) + [main]
                state.mainMean += (min(main, mainLimit * 2) - state.mainMean) * part
                state.wholeMean += (min(main + work + other, limit * 2) - state.wholeMean) * part
                state.over = state.mainMean > mainLimit || state.wholeMean > limit ? state.over + 1 : 0
            }
            state.spend(main: main, other: work + other, now)
        }
    }

    /// Work that made no picture: a look at the screen for a touch, or for nothing.
    func spent(main: Double, at now: Double) {
        state.withLock { $0.spend(main: main, other: 0, now) }
    }

    /// Is the battery saver on, or the device warm (`isCalm`)? Is it hot (`isHot`)?
    func device(isCalm: Bool, isHot: Bool) {
        state.withLock { state in
            state.isCalm = isCalm
            state.isPaused = isHot
        }
    }

    /// In how many ms the next picture may be, for one that was `last`.
    func wait(since last: Double, at now: Double) -> Double {
        state.withLock { state in
            state.whole.pay(now)
            state.main.pay(now)
            let usual = last + (state.isCalm ? Pace.calm : Pace.usual) - now
            return max(0, usual, min(Pace.slowest, max(state.whole.wait, state.main.wait)))
        }
    }

    var isPaused: Bool { state.withLock { $0.isPaused } }

    /// Is it too much for this device, even at the slowest? One hiccup is not: it takes several pictures in a row.
    var isOver: Bool { state.withLock { $0.over >= Pace.enough } }

    /// Is one more look at the screen, for a touch, still cheap? By the middle one of the last pictures: a hiccup does not
    /// lose the touches after it.
    var isLight: Bool {
        state.withLock { state in
            let lately = state.lately.sorted()
            return lately.count < Pace.few || lately[lately.count / 2] * Pace.mainShare <= Pace.usual * 2
        }
    }
}
