#if canImport(UIKit) && !os(watchOS)
import FitaCrash
import UIKit

/// What UIKit says about the app's start and its screens, for the device traces: four methods of `UIViewController`, the
/// app's notifications and the frames. The rules are in `AppStart` and `ScreenTimes`. It is there only while Fita may
/// want them: turned off in Fita, which is the default, the methods go back to being the app's own.
///
/// Everything happens on the main thread, where UIKit says these things. What is measured goes on to another queue.
@MainActor
final class DrawingHooks: NSObject {
    private static var current: DrawingHooks?
    private static var swizzles: [Selector: Swizzle] = [:]

    private weak var client: Client?
    private let screens: Bool
    private var drawing: Drawing
    private var tokens: [NSObjectProtocol] = []
    private var link: CADisplayLink?

    /// Puts the hooks, or takes them out, by what the client measures now. From any thread.
    nonisolated static func follow(_ target: Client, screens: Bool) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { follow(target, screens: screens) }
            return
        }
        MainActor.assumeIsolated {
            if target.measuresTraces {
                if current?.client === target { return }
                current?.stop()
                current = DrawingHooks(target, screens: screens)
            } else if current?.client === target || current?.client == nil {
                current?.stop()
                current = nil
            }
        }
    }

    /// A `.fitaScreen` appeared.
    nonisolated static func named(_ name: String) {
        onMain { $0.drawing.named(name) }
    }

    /// A controller told of by another thread is the app's bug, and not ours to stop at.
    private nonisolated static func onMain(_ body: @MainActor (DrawingHooks) -> Void) {
        guard Thread.isMainThread else { return }
        MainActor.assumeIsolated {
            guard let current else { return }
            body(current)
            current.askForFrames()
        }
    }

    private init(_ client: Client, screens: Bool) {
        self.client = client
        self.screens = screens
        drawing = Drawing(.current())
        super.init()
        listen("UIApplicationDidFinishLaunchingNotification") { $0.drawing.launched(at: fita_ticks()) }
        // an app with scenes and one without them say it in different ways
        for name in ["UISceneWillEnterForeground", "UIApplicationWillEnterForeground", "UIApplicationDidBecomeActive"] {
            listen("\(name)Notification") { $0.drawing.foreground(at: fita_ticks()) }
        }
        listen("UIApplicationDidEnterBackgroundNotification") { $0.drawing.background() }

        DrawingHooks.swap(#selector(UIViewController.viewDidLoad)) { hooks, controller in
            hooks.drawing.loaded(ObjectIdentifier(controller), hooks.kind(controller), at: fita_ticks())
        }
        DrawingHooks.swapAnimated(#selector(UIViewController.viewWillAppear(_:))) { hooks, controller in
            hooks.drawing.willAppear(ObjectIdentifier(controller), hooks.kind(controller), at: fita_ticks())
        }
        DrawingHooks.swapAnimated(#selector(UIViewController.viewDidAppear(_:))) { hooks, controller in
            let name = hooks.kind(controller) == .screen ? Client.screenName(fromClass: String(describing: type(of: controller))) : nil
            hooks.report(hooks.drawing.didAppear(ObjectIdentifier(controller), name: name))
        }
        DrawingHooks.swapAnimated(#selector(UIViewController.viewDidDisappear(_:))) { hooks, controller in
            hooks.drawing.didDisappear(ObjectIdentifier(controller))
        }
        askForFrames()
    }

    private func stop() {
        for token in tokens { NotificationCenter.default.removeObserver(token) }
        tokens = []
        link?.invalidate()
        link = nil
        DrawingHooks.swizzles = DrawingHooks.swizzles.filter { !$0.value.undo() }
    }

    private func listen(_ name: String, _ body: @escaping @MainActor (DrawingHooks) -> Void) {
        tokens.append(
            NotificationCenter.default.addObserver(forName: Notification.Name(name), object: nil, queue: nil) { _ in
                DrawingHooks.onMain(body)
            })
    }

    // MARK: - The controllers

    private typealias Seen = @MainActor (DrawingHooks, UIViewController) -> Void

    private static func swap(_ selector: Selector, _ seen: @escaping Seen) {
        guard swizzles[selector] == nil else { return }
        swizzles[selector] = Swizzle(UIViewController.self, selector) { block(selector, $0, seen) }
    }

    private static func swapAnimated(_ selector: Selector, _ seen: @escaping Seen) {
        guard swizzles[selector] == nil else { return }
        swizzles[selector] = Swizzle(UIViewController.self, selector) { blockAnimated(selector, $0, seen) }
    }

    // `nonisolated`: a block made in the main actor stops the app when another thread calls it, and a controller loaded
    // off the main thread, which is wrong but works, would start to crash

    private nonisolated static func block(_ selector: Selector, _ before: IMP, _ seen: @escaping Seen) -> Any {
        let original = unsafeBitCast(before, to: (@convention(c) (AnyObject, Selector) -> Void).self)
        let block: @convention(block) (AnyObject) -> Void = { controller in
            tell(seen, controller)
            original(controller, selector)
        }
        return block
    }

    private nonisolated static func blockAnimated(_ selector: Selector, _ before: IMP, _ seen: @escaping Seen) -> Any {
        let original = unsafeBitCast(before, to: (@convention(c) (AnyObject, Selector, Bool) -> Void).self)
        let block: @convention(block) (AnyObject, Bool) -> Void = { controller, animated in
            tell(seen, controller)
            original(controller, selector, animated)
        }
        return block
    }

    private nonisolated static func tell(_ seen: @escaping Seen, _ controller: AnyObject) {
        guard let controller = controller as? UIViewController else { return }
        onMain { seen($0, controller) }
    }

    /// The same screens the SDK counts (`AppHooks.isScreen`), and the controllers SwiftUI puts around its own.
    private func kind(_ controller: UIViewController) -> ScreenTimes.Kind? {
        if AppHooks.isScreen(controller) { return screens ? .screen : nil }
        // `UIHostingController<Content>`, `NavigationStackHostingController<…>`
        return String(describing: type(of: controller)).prefix { $0 != "<" }.hasSuffix("HostingController") ? .host : nil
    }

    // MARK: - The frames

    /// Asks for frames while something waits for one. In the background there are none.
    private func askForFrames() {
        guard drawing.isWaiting else {
            link?.invalidate()
            link = nil
            return
        }
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(frame(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func frame(_ link: CADisplayLink) {
        for measured in drawing.frame(at: fita_ticks()) { report(measured) }
        askForFrames()
    }

    private func report(_ measured: Drawing.Measured?) {
        if let measured { client?.measured(measured) }
    }
}
#endif
