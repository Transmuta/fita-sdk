#if os(iOS)
import Fita
import UIKit

/// When the screen is looked at, on the main thread: after something may have changed on it, and never more often than
/// `Pace` says. All the rest is in the `Darkroom`.
@MainActor
final class ScreenCamera {
    /// After something changes, for what comes with it to change too.
    private static let settle = 100.0
    private static let deviceEvery = 10_000.0
    private static let maxShown = 4
    /// Right after Core Animation's own, which sends to the screen what changed: from there on, what the views say is what
    /// the screen has.
    private static let order: CFIndex = 2_000_001

    private static var current: ScreenCamera?

    private let session: Session
    private let pace = Pace()
    private let room: Darkroom
    private var observer: CFRunLoopObserver?
    private var tokens: [NSObjectProtocol] = []
    /// How many times the main thread ended what it had to do: the same number, and nothing changed.
    private var passes = 0
    private var isScheduled = false
    /// It is time for a picture, as soon as the main thread ends what it is doing.
    private var isDue = false
    private var last = -Double.infinity
    private var lookedAtDevice = -Double.infinity
    private var seen: (scene: Scene, windows: [UIWindow], passes: Int)?
    /// The first of the two looks at a screen with a piece that shows.
    private var first: (blocks: [Block], turn: Int)?
    private var keyboard: CGRect?
    fileprivate var isFingerDown = false

    /// Puts a camera on `session`. From any thread.
    nonisolated static func watch(_ session: Session) {
        onMain {
            let camera = ScreenCamera(session)
            current = camera
            session.use(
                .init(
                    look: { [weak camera] in onMain { [weak camera] in camera?.schedule() } },
                    close: { [weak camera] in onMain { [weak camera] in camera?.close() } }))
        }
    }

    private nonisolated static func onMain(_ body: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread { MainActor.assumeIsolated(body) } else { DispatchQueue.main.async { MainActor.assumeIsolated(body) } }
    }

    private init(_ session: Session) {
        self.session = session
        let press = Press()
        room = Darkroom(session, pace, ticks: { Meter.clock() }, press: press.print)
        let observer = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue, true, ScreenCamera.order,
            ScreenCamera.onPass)
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
        // as text: UIKit's constants belong to the main thread. The keyboard is there until it says it is gone
        listen("UIKeyboardWillShowNotification") { $0.keyboard = $1 }
        listen("UIKeyboardDidChangeFrameNotification") { $0.keyboard = $1 }
        listen("UIKeyboardDidHideNotification") { camera, _ in camera.keyboard = nil }
        Fingers.watch()
    }

    private func close() {
        if let observer { CFRunLoopObserverInvalidate(observer) }
        observer = nil
        for token in tokens { NotificationCenter.default.removeObserver(token) }
        tokens = []
        seen = nil
        Fingers.leave()
        if ScreenCamera.current === self { ScreenCamera.current = nil }
    }

    private func listen(_ name: String, _ body: @escaping @MainActor @Sendable (ScreenCamera, CGRect?) -> Void) {
        tokens.append(
            NotificationCenter.default.addObserver(forName: Notification.Name(name), object: nil, queue: nil) { note in
                let frame = (note.userInfo?["UIKeyboardFrameEndUserInfoKey"] as? NSValue)?.cgRectValue
                guard Thread.isMainThread else { return }
                MainActor.assumeIsolated { if let camera = ScreenCamera.current { body(camera, frame) } }
            })
    }

    // MARK: - When

    private nonisolated static let onPass: @Sendable (CFRunLoopObserver?, CFRunLoopActivity) -> Void = { _, _ in
        MainActor.assumeIsolated { ScreenCamera.current?.passed() }
    }

    /// The main thread has nothing else to do for now.
    private func passed() {
        passes &+= 1
        if isDue {
            isDue = false
            take()
        } else if session.recorder.isRecording {
            schedule()
        }
    }

    private func schedule() {
        if isScheduled || isDue { return }
        after(max(ScreenCamera.settle, pace.wait(since: last, at: Meter.clock())))
    }

    private func after(_ milliseconds: Double) {
        isScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int(milliseconds))) { [weak self] in
            MainActor.assumeIsolated {
                self?.isScheduled = false
                self?.isDue = true
            }
        }
    }

    private func take() {
        // of processor: a device busy with something else is not a recording that weighs
        let from = Meter.now()
        let now = Session.now()
        last = Meter.clock()
        device(last)
        let isSecond = first != nil
        let before = first
        first = nil
        guard session.recorder.isOn(now), !pace.isPaused, !room.isBusy else {
            // not yet: right after a screen that is not recorded, or with one still being made. What is on this one is to be
            // taken. While the device is hot, only what changes asks again
            if !pace.isPaused, session.recorder.isOn(now + Int64(Pace.usual)) { schedule() }
            return
        }
        let turn = session.turn.now
        guard let reader = read() else { return }
        var scene = reader.scene
        var shown: [Int: Shown] = [:]
        if scene.shown > 0 {
            let isStill = !isFingerDown && reader.pieces.contains(where: \.isSteady)
            if isStill, !isSecond {
                // what the screen has may be of a moment before: the pixels only go if nothing moved until the next look
                first = (scene.blocks, turn)
                pace.spent(main: Meter.now() - from, at: Meter.clock())
                return after(ScreenCamera.settle)
            }
            if isStill, let before, before.turn == turn, before.blocks == scene.blocks { shown = copies(reader.pieces, scene) }
            scene.coverShown(except: Set(shown.keys))
        }
        room.develop(Shot(scene: scene, shown: shown, turn: turn, at: now, onMain: Meter.now() - from))
    }

    private func device(_ now: Double) {
        if now - lookedAtDevice < ScreenCamera.deviceEvery { return }
        lookedAtDevice = now
        let process = ProcessInfo.processInfo
        let heat = process.thermalState
        pace.device(isCalm: process.isLowPowerModeEnabled || heat != .nominal, isHot: heat == .serious || heat == .critical)
    }

    // MARK: - What is on the screen

    private func read() -> Reader<Sight>? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let front = scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
        else { return nil }
        let density = Double(front.screen.scale)
        let pixels = Move(a: density, d: density)
        let whole = Frame(front.coordinateSpace.bounds)
        let screen = pixels.area(Frame(width: whole.width, height: whole.height))
        // the ones of the system (the keyboard, what is above a text being selected) are not the app's screen
        let windows = front.windows.filter { !$0.isHidden && !ScreenCamera.isOfSystem($0) }
            .sorted { $0.windowLevel.rawValue < $1.windowLevel.rawValue }
        if screen.isEmpty || windows.isEmpty { return nil }
        var reader = Reader(Sight(), Scene(screen: screen, density: density))
        for window in windows { reader.read(window: window, pixels) }
        if let keyboard {
            reader.cover(pixels.area(Frame(front.screen.coordinateSpace.convert(keyboard, to: front.coordinateSpace))))
        }
        reader.end()
        seen = (reader.scene, windows, passes)
        return reader
    }

    private static func isOfSystem(_ window: UIWindow) -> Bool {
        let name = NSStringFromClass(type(of: window))
        return name.contains("Keyboard") || name.contains("TextEffects")
    }

    /// The pixels of what the app shows, each piece apart. One that cannot be copied is not here.
    private func copies(_ pieces: [Reader<Sight>.Piece], _ scene: Scene) -> [Int: Shown] {
        let scale = Drawing.scale(scene.screen)
        var out: [Int: Shown] = [:]
        for piece in pieces.filter(\.isSteady).prefix(ScreenCamera.maxShown) {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = false
            let size = CGSize(width: max(1, Double(piece.seen.width) * scale), height: max(1, Double(piece.seen.height) * scale))
            let place = CGRect(
                x: Double(piece.whole.left - piece.seen.left) * scale, y: Double(piece.whole.top - piece.seen.top) * scale,
                width: Double(piece.whole.width) * scale, height: Double(piece.whole.height) * scale)
            var isDrawn = false
            let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                isDrawn = piece.view.drawHierarchy(in: place, afterScreenUpdates: false)
            }
            if isDrawn, let pixels = image.cgImage { out[piece.number] = Pixels(pixels).shown }
        }
        return out
    }

    // MARK: - The fingers

    /// One came down here, in the coordinates of its window. `nil`: where it was may not be told.
    fileprivate func down(_ point: CGPoint, in window: UIWindow) -> Place? {
        guard session.recorder.isOn(Session.now()), !pace.isPaused else { return nil }
        if seen?.passes != passes {
            // a keypad may have just appeared: without knowing, the place is not told
            guard pace.isLight else { return nil }
            let from = Meter.now()
            _ = read()
            pace.spent(main: Meter.now() - from, at: Meter.clock())
        }
        guard let seen, seen.passes == passes, seen.windows.contains(window) else { return nil }
        let scene = seen.scene
        let at = Move(window.layer).then(Move(a: scene.density, d: scene.density)).area(Frame(x: point.x, y: point.y))
        guard scene.mayTell(at.left, at.top) else { return nil }
        return Place(
            x: scene.points(at.left), y: scene.points(at.top), width: scene.points(scene.screen.width),
            height: scene.points(scene.screen.height))
    }

    fileprivate func tapped(_ place: Place, _ at: Int64) {
        let turn = session.turn
        let of = turn.now
        let recorder = session.recorder
        let meter = session.link.meter
        session.queue.async { meter.measure { if of == turn.now { recorder.touch(place, at) } } }
    }

    fileprivate static func withCurrent(_ body: (ScreenCamera) -> Void) {
        if let current { body(current) }
    }
}

/// Where a finger comes down on a window, and goes up again without having moved. It sees what the window gets, which goes
/// on as it would without the SDK.
@MainActor
private enum Fingers {
    /// How far a finger goes before it is dragging something, in points.
    private static let slop = 10.0

    private static var swizzle: Swizzle?
    /// The finger that may be a tap.
    private static var tap: (place: Place, from: CGPoint, at: Int64)?

    static func watch() {
        if swizzle == nil { swizzle = Swizzle(UIWindow.self, #selector(UIWindow.sendEvent(_:)), block) }
    }

    static func leave() {
        tap = nil
        if swizzle?.undo() == true { swizzle = nil }
    }

    // `nonisolated`, as in Fita's own hooks: a block made in the main actor stops the app when another thread calls it
    private nonisolated static func block(_ before: IMP) -> Any {
        let selector = #selector(UIWindow.sendEvent(_:))
        let original = unsafeBitCast(before, to: (@convention(c) (AnyObject, Selector, AnyObject) -> Void).self)
        let block: @convention(block) (AnyObject, AnyObject) -> Void = { window, event in
            if Thread.isMainThread, let window = window as? UIWindow, let event = event as? UIEvent {
                MainActor.assumeIsolated { ScreenCamera.withCurrent { see(event, window, $0) } }
            }
            original(window, selector, event)
        }
        return block
    }

    private static func see(_ event: UIEvent, _ window: UIWindow, _ camera: ScreenCamera) {
        guard event.type == .touches, let touches = event.allTouches, let touch = touches.first else { return }
        camera.isFingerDown = touches.contains { $0.phase != .ended && $0.phase != .cancelled }
        // two fingers are not a tap
        guard touches.count == 1 else {
            tap = nil
            return
        }
        let point = touch.location(in: nil)
        switch touch.phase {
        case .began:
            tap = touch.window === window ? camera.down(point, in: window).map { ($0, point, Session.now()) } : nil
        case .moved:
            if let from = tap?.from, hypot(point.x - from.x, point.y - from.y) > slop { tap = nil }
        case .ended:
            if let tap { camera.tapped(tap.place, tap.at) }
            tap = nil
        case .cancelled:
            tap = nil
        default:
            break
        }
    }
}
#endif
