import Fita
import Foundation

/// The pixels of a piece the app shows, and what they add up to.
struct Shown: Sendable {
    let image: any Sendable
    /// So that a change in them is seen.
    let sum: @Sendable () -> Int
}

/// What was read of the screen, on the main thread.
struct Shot: Sendable {
    let scene: Scene
    let shown: [Int: Shown]
    /// The screen it is of (`Turn`).
    let turn: Int
    /// In ms since 1970.
    let at: Int64
    /// What the main thread took, in ms.
    let onMain: Double
}

/// What becomes of a shot, on the recording's queue: the colours, the picture and its file. A picture like the last one goes
/// no further than its colours, and one that is late, or could not be made, is thrown away.
final class Darkroom: @unchecked Sendable {
    /// Draws it and makes a JPEG with this quality. `nil`: it could not.
    typealias Press = (Drawing, [Int: Shown], _ quality: Double) -> Data?

    private let session: Session
    private let pace: Pace
    private let press: Press
    private let ticks: @Sendable () -> Double
    private let busy = Locked(false)
    /// Only in the session's queue.
    private var last: Int?

    init(_ session: Session, _ pace: Pace, ticks: @escaping @Sendable () -> Double, press: @escaping Press) {
        self.session = session
        self.pace = pace
        self.ticks = ticks
        self.press = press
    }

    /// Is one still being made?
    var isBusy: Bool { busy.withLock { $0 } }

    func develop(_ shot: Shot) {
        busy.withLock { $0 = true }
        session.queue.async {
            let from = Meter.now()
            self.make(shot)
            let work = Meter.now() - from
            self.pace.took(main: shot.onMain, work: work, other: self.session.link.meter.take(), at: self.ticks())
            if self.pace.isOver { self.session.tooMuch() }
            self.busy.withLock { $0 = false }
        }
    }

    private func make(_ shot: Shot) {
        let recorder = session.recorder
        guard shot.turn == session.turn.now else { return }
        let drawing = Drawing(shot.scene)
        var hasher = Hasher()
        hasher.combine(drawing)
        for number in shot.shown.keys.sorted() { hasher.combine(shot.shown[number]?.sum()) }
        let now = hasher.finalize()
        if now == last, !recorder.isBlank { return }
        guard let data = file(drawing, shot.shown), shot.turn == session.turn.now else { return }
        last = now
        let screen = shot.scene.screen
        recorder.frame(
            "data:image/jpeg;base64," + data.base64EncodedString(), shot.scene.points(screen.width), shot.scene.points(screen.height),
            shot.at)
    }

    /// `nil` when it does not fit either way.
    private func file(_ drawing: Drawing, _ shown: [Int: Shown]) -> Data? {
        for quality in [Drawing.quality, Drawing.lowQuality] {
            guard let data = press(drawing, shown, quality) else { return nil }
            if data.count <= Drawing.maxBytes { return data }
        }
        return nil
    }
}
