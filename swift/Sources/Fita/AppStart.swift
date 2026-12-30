import FitaCrash
import Foundation

/// What the C half heard before the SDK was on (`fita_launch_read`): it listens from before `main`, because iOS takes
/// `ActivePrewarm` out of the environment during the launch. The times are in `fita_ticks`; `nil`, it has not happened,
/// or cannot be known.
struct Launch {
    var prewarmed = false
    var born: Double?
    /// The end of the launch.
    var launched: Double?
    /// The first time in the foreground.
    var foreground: Double?
    var inBackground = false

    static func current() -> Launch {
        var read = fita_launch()
        fita_launch_read(&read)
        func known(_ time: Double) -> Double? { time < 0 ? nil : time }
        return Launch(
            prewarmed: read.prewarmed != 0, born: known(read.born), launched: known(read.launched), foreground: known(read.foreground),
            inBackground: read.in_background != 0)
    }
}

/// The app's start (`docs/new-language.md`, "The app's start"). The same rules as React Native's `FitaStarts.mm`:
///
///   - cold: the process was born for the person to open the app. From its birth to the first drawing of the app's own
///     content, once per process. A process iOS prewarmed, or born for something else (more than 2 s between the end of
///     the launch and the foreground), has no cold start;
///   - warm: the app had already been drawn, went to the background and comes back. From the way back to the first
///     drawing;
///   - coming back from the notification or control center is no start: the app never left the foreground.
///
/// Turned on after the launch ended and the app came to the foreground, the SDK cannot know whether something was already
/// drawn: there is no cold start. iOS may say the foreground before the end of the launch, and there nothing was.
struct AppStart {
    enum Kind: String {
        case cold, warm

        /// Past this, in milliseconds, something else was in the way.
        var max: Double { self == .cold ? 60_000 : 10_000 }
    }

    struct Measured: Equatable {
        let kind: Kind
        let from: Double
        let ms: Double
    }

    /// Between the end of the launch and the foreground: past this, the process was born for something else.
    private static let maxGap = 2000.0

    private var launch: Launch
    private var going: (kind: Kind, from: Double)?
    /// The frames since what is being waited for; `nil`, nothing is.
    private var frames: Int?
    /// The app's content was on the screen in this process.
    private(set) var isDrawn = false

    init(_ launch: Launch) {
        self.launch = launch
        guard launch.foreground != nil else { return }
        if launch.launched == nil, !launch.prewarmed, let born = launch.born { going = (.cold, born) }
        content()
    }

    var isWaiting: Bool { frames != nil }

    mutating func launched(at now: Double) {
        if launch.launched == nil { launch.launched = now }
    }

    /// An app with scenes and one without them say it in different ways, and more than once: the first one counts.
    mutating func foreground(at now: Double) {
        guard launch.foreground != nil else {
            launch.foreground = now
            launch.inBackground = false
            let onTime = launch.launched.map { now - $0 <= AppStart.maxGap } ?? true
            if !launch.prewarmed, onTime, let born = launch.born { going = (.cold, born) }
            return
        }
        guard launch.inBackground else { return }
        launch.inBackground = false
        guard isDrawn else { return }
        going = (.warm, now)
        // the content is already there: what is left is the drawing
        frames = 0
    }

    mutating func background() {
        launch.inBackground = true
        // the person left before the first drawing
        going = nil
    }

    /// The first controller of the app entered a window.
    mutating func content() {
        if !isDrawn, frames == nil { frames = 0 }
    }

    /// A frame. The first one puts the content on the screen, and the second says it is there.
    mutating func frame(at now: Double) -> Measured? {
        guard let count = frames else { return nil }
        frames = count + 1
        if count < 1 { return nil }
        frames = nil
        isDrawn = true
        guard let (kind, from) = going else { return nil }
        going = nil
        let ms = now - from
        return (0...kind.max).contains(ms) ? Measured(kind: kind, from: from, ms: ms) : nil
    }
}
