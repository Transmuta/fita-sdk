import Foundation

/// How long a screen took to appear: from the moment iOS begins to bring its controller (`viewDidLoad`, or
/// `viewWillAppear` when it was already loaded) to the second frame after `viewWillAppear`, which is when it has been
/// drawn. It only counts once `viewDidAppear` says the person got there.
///
/// Without a known beginning there is no time: the first screen, which belongs to the app's start, and the one the app
/// names by hand (`Fita.screen`). A SwiftUI screen comes inside a controller of SwiftUI's own, with no name; the
/// `.fitaScreen` that appears with it gives it one.
struct ScreenTimes {
    enum Kind {
        /// A controller of the app's own.
        case screen
        /// The one SwiftUI puts around a screen: `UIHostingController` and its kin.
        case host
    }

    struct Drawn: Equatable {
        let name: String
        let from: Double
        let ms: Double
    }

    private struct Showing {
        let kind: Kind
        let from: Double
        var isAppearing: Bool
        var frames = 0
        var drawn: Double?
        var isSeen = false
        var name: String?
    }

    /// Past this, in milliseconds, something else was in the way.
    private static let max = 10_000.0

    private var showing: [ObjectIdentifier: Showing] = [:]
    /// The ones on the screen: a dismissal the person gave up on tells them again that they appear.
    private var shown: Set<ObjectIdentifier> = []

    var isWaiting: Bool { showing.values.contains { $0.drawn == nil } }

    mutating func loaded(_ id: ObjectIdentifier, _ kind: Kind, at now: Double) {
        // the address may have belonged to another controller
        shown.remove(id)
        showing[id] = Showing(kind: kind, from: now, isAppearing: false)
    }

    mutating func willAppear(_ id: ObjectIdentifier, _ kind: Kind, at now: Double) {
        if shown.contains(id) { return }
        if var loaded = showing[id], !loaded.isAppearing {
            loaded.isAppearing = true
            loaded.frames = 0
            showing[id] = loaded
        } else {
            showing[id] = Showing(kind: kind, from: now, isAppearing: true)
        }
    }

    /// `name`, of a controller of the app's own.
    mutating func didAppear(_ id: ObjectIdentifier, name: String?) -> Drawn? {
        shown.insert(id)
        guard showing[id]?.isAppearing == true else {
            showing[id] = nil
            return nil
        }
        showing[id]?.isSeen = true
        if let name { showing[id]?.name = name }
        return finish(id)
    }

    mutating func didDisappear(_ id: ObjectIdentifier) {
        shown.remove(id)
        showing[id] = nil
    }

    /// A `.fitaScreen` appeared: it is inside the SwiftUI controller that is appearing. Of several, one inside the other,
    /// the first to begin is the one the person waited for.
    mutating func named(_ name: String) {
        let hosts = showing.filter { $0.value.kind == .host && $0.value.isAppearing && $0.value.name == nil }
        if let first = hosts.min(by: { $0.value.from < $1.value.from }) { showing[first.key]?.name = name }
    }

    mutating func frame(at now: Double) -> [Drawn] {
        var out: [Drawn] = []
        for (id, screen) in showing where screen.drawn == nil {
            guard screen.frames >= 1 else {
                showing[id]?.frames += 1
                continue
            }
            guard screen.isAppearing else {
                // loaded ahead of time (a tab, a page): it begins when it is about to appear
                showing[id] = nil
                continue
            }
            showing[id]?.drawn = now
            if let drawn = finish(id) { out.append(drawn) }
        }
        return out
    }

    /// The app left the screen: what was being measured has no end.
    mutating func cancel() {
        showing = [:]
    }

    /// The time, once the screen was drawn and the person got there.
    private mutating func finish(_ id: ObjectIdentifier) -> Drawn? {
        guard let screen = showing[id], screen.isSeen, let end = screen.drawn else { return nil }
        showing[id] = nil
        let ms = end - screen.from
        guard let name = screen.name, (0...ScreenTimes.max).contains(ms) else { return nil }
        return Drawn(name: name, from: screen.from, ms: ms)
    }
}

/// The app's start and its screens, from what UIKit says to the times that go. Only touched on the main thread.
struct Drawing {
    enum Measured: Equatable {
        case start(AppStart.Measured)
        case screen(ScreenTimes.Drawn)
    }

    private(set) var start: AppStart
    private var screens = ScreenTimes()

    init(_ launch: Launch) {
        start = AppStart(launch)
    }

    /// Whether the next frame matters.
    var isWaiting: Bool { start.isWaiting || screens.isWaiting }

    /// `kind`: `nil` for a controller that is no screen (it groups others, or belongs to the system).
    mutating func loaded(_ id: ObjectIdentifier, _ kind: ScreenTimes.Kind?, at now: Double) {
        if let kind, start.isDrawn { screens.loaded(id, kind, at: now) }
    }

    mutating func willAppear(_ id: ObjectIdentifier, _ kind: ScreenTimes.Kind?, at now: Double) {
        start.content()
        if let kind, start.isDrawn { screens.willAppear(id, kind, at: now) }
    }

    mutating func didAppear(_ id: ObjectIdentifier, name: String?) -> Measured? {
        // the app turned the SDK on with its window already up, and before the first drawing
        start.content()
        return screens.didAppear(id, name: name).map(Measured.screen)
    }

    mutating func didDisappear(_ id: ObjectIdentifier) { screens.didDisappear(id) }

    mutating func named(_ name: String) { screens.named(name) }

    mutating func launched(at now: Double) { start.launched(at: now) }

    mutating func foreground(at now: Double) { start.foreground(at: now) }

    mutating func background() {
        start.background()
        screens.cancel()
    }

    mutating func frame(at now: Double) -> [Measured] {
        // a screen that began before the app's first drawing is not measured: there is none here yet
        let screens = screens.frame(at: now).map(Measured.screen)
        return (start.frame(at: now).map { [.start($0)] } ?? []) + screens
    }
}
