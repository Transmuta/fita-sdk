#if canImport(UIKit) && !os(watchOS)
import FitaCrash
import ObjectiveC
import UIKit

/// What the SDK catches by itself in the app: the screens (`viewDidAppear` of every `UIViewController` of the
/// app's own), the app's launch with the startup time, and the app going to the background (the queue goes to disk).
enum AppHooks {
    private nonisolated(unsafe) static weak var client: Client?
    private nonisolated(unsafe) static var screens = false
    private nonisolated(unsafe) static var swizzled = false
    private static let lock = NSLock()

    /// Installs the hooks and returns how to turn them off (`close`).
    static func install(_ target: Client, options: FitaOptions) -> () -> Void {
        lock.lock()
        client = target
        screens = options.screens
        if options.screens && !swizzled {
            swizzled = true
            swizzleViewDidAppear()
        }
        lock.unlock()

        if Thread.isMainThread {
            fita_remember_main_thread()
        } else {
            DispatchQueue.main.async { fita_remember_main_thread() }
        }

        // the names of the notifications as text: UIKit's constants belong to the main thread in Swift 6, and
        // `start` can come from any thread
        let center = NotificationCenter.default
        let active = Notification.Name("UIApplicationDidBecomeActiveNotification")
        let background = Notification.Name("UIApplicationDidEnterBackgroundNotification")
        var tokens: [NSObjectProtocol] = []
        let opened = Once()
        if options.appOpen {
            tokens.append(center.addObserver(forName: active, object: nil, queue: nil) { _ in
                let cold = opened.first()
                var startMillis: Int?
                let start = fita_process_start()
                if cold, start > 0 {
                    let elapsed = Date().timeIntervalSince1970 - start
                    if elapsed > 0, elapsed < 60 { startMillis = Int(elapsed * 1000) }
                }
                target.appOpened(cold: cold, startMillis: startMillis)
            })
        }
        tokens.append(center.addObserver(forName: background, object: nil, queue: nil) { _ in
            target.backgrounded()
        })
        for name in ["UIApplicationWillEnterForegroundNotification", active.rawValue] {
            tokens.append(center.addObserver(forName: Notification.Name(name), object: nil, queue: nil) { _ in
                target.foregrounded()
            })
        }
        return {
            for token in tokens { center.removeObserver(token) }
            lock.lock()
            if client === target { screens = false }
            lock.unlock()
        }
    }

    private static func swizzleViewDidAppear() {
        let original = #selector(UIViewController.viewDidAppear(_:))
        let replacement = #selector(UIViewController.fita_viewDidAppear(_:))
        guard let a = class_getInstanceMethod(UIViewController.self, original),
              let b = class_getInstanceMethod(UIViewController.self, replacement)
        else { return }
        method_exchangeImplementations(a, b)
    }

    /// `true` only the first time.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false

        func first() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    /// The screen of a controller: only the app's own (not the system's, nor the one that wraps SwiftUI,
    /// which counts through `.fitaScreen`), and not the ones that only group others (navigation, tabs).
    @MainActor
    static func isScreen(_ controller: UIViewController) -> Bool {
        if controller is UINavigationController || controller is UITabBarController
            || controller is UISplitViewController || controller is UIPageViewController {
            return false
        }
        return Bundle(for: type(of: controller)) == Bundle.main
    }

    @MainActor
    static func appeared(_ controller: UIViewController) {
        lock.lock()
        let target = screens ? client : nil
        lock.unlock()
        guard let target, isScreen(controller) else { return }
        // the name comes from the class, like the Activity on Android (the title is text on the screen: it changes
        // with the language and can have the user's data)
        target.screen(Client.screenName(fromClass: String(describing: type(of: controller))))
    }
}

extension UIViewController {
    @objc dynamic func fita_viewDidAppear(_ animated: Bool) {
        // after the swap, this name calls the original `viewDidAppear`
        fita_viewDidAppear(animated)
        AppHooks.appeared(self)
    }
}
#endif
