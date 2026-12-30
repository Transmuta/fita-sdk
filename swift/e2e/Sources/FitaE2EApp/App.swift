// The simulator's test app (e2e/ios-simulator.sh): the same scenario as on Linux, but with the real iOS. The
// `checkout` screen is a `UIViewController` pushed onto a navigation, which the SDK catches by itself through
// `viewDidAppear`; the error that escapes is an `NSException` raised on the main thread, which the Objective-C
// hook records before the app dies. The result comes out on a line `FITA_E2E_RESULT <code>`.
#if canImport(UIKit)
import Fita
import Scenario
import SwiftUI
import UIKit

final class CheckoutViewController: UIViewController {
    var appeared: (() -> Void)?
    /// Seconds of work before the first drawing, for the device traces.
    var slowness = 0.0

    override func viewDidLoad() {
        super.viewDidLoad()
        if slowness > 0 { Thread.sleep(forTimeInterval: slowness) }
        title = "checkout"
        view.backgroundColor = .systemBackground
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        let done = appeared
        appeared = nil
        // Fita counts the screen in the swapped viewDidAppear, which runs before this body ends
        done?()
    }
}

struct Profile: View {
    var body: some View { Text(verbatim: "profile").fitaScreen("profile") }
}

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    @MainActor static var navigation: UINavigationController?
    @MainActor private static var active = false
    @MainActor private static var waiting: [CheckedContinuation<Void, Never>] = []

    /// In which order, and when, this iOS says that the app opened: it explains a start that did not come out.
    override init() {
        super.init()
        guard ProcessInfo.processInfo.environment["FITA_E2E_COMMAND"] == "traces" else { return }
        AppDelegate.say("born")
        let names = [
            "UIApplicationDidFinishLaunching", "UISceneWillEnterForeground",
            "UIApplicationWillEnterForeground", "UIApplicationDidBecomeActive",
        ]
        for name in names {
            NotificationCenter.default.addObserver(forName: Notification.Name("\(name)Notification"), object: nil, queue: nil) { _ in
                AppDelegate.say(name)
            }
        }
    }

    nonisolated private static func say(_ what: String) {
        print("FITA_E2E_LAUNCH \(Int(ProcessInfo.processInfo.systemUptime * 1000)) \(what)")
    }

    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        let navigation = UINavigationController(rootViewController: UIViewController())
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        self.window = window
        AppDelegate.navigation = navigation

        AppDelegate.say("the app's own code")
        let command = ProcessInfo.processInfo.environment["FITA_E2E_COMMAND"] ?? CommandLine.arguments.dropFirst().first ?? "scenario"
        let platform = Scenario.Platform(
            showScreen: { await AppDelegate.showCheckout() },
            crash: { reason in
                DispatchQueue.main.async {
                    NSException(name: .internalInconsistencyException, reason: reason, userInfo: nil).raise()
                }
                Thread.sleep(forTimeInterval: 30)
            }
        )
        Scenario.begin(command)
        if command == "replay" { Replay.begin(window) }
        // the script opens it, puts another app in front and comes back: it stays open
        if command == "starts" { return true }
        Task.detached {
            // the steps end by turning the SDK off, and iOS can say the app opened only after the screen appears
            await AppDelegate.opened()
            let code: Int32
            switch command {
            case "traces": code = await AppDelegate.traces()
            case "replay": code = await Replay.run(Scenario.directory.appendingPathComponent("queue/replay"))
            default: code = await Scenario.main(command, platform)
            }
            print("FITA_E2E_RESULT \(code)")
            fflush(stdout)
            // simctl loses the last line of an app that exits right after writing it
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            exit(code)
        }
        return true
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        // in the next turn: whoever listens to the same notification, like the SDK, has already heard it
        DispatchQueue.main.async {
            AppDelegate.active = true
            for continuation in AppDelegate.waiting { continuation.resume() }
            AppDelegate.waiting = []
        }
    }

    /// Returns once iOS has said the app is open.
    @MainActor
    static func opened() async {
        if active { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    static func traces() async -> Int32 {
        // the first drawing belongs to the app's start
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        return await Scenario.traces(
            .init(
                checkout: { await showCheckout(slowness: Scenario.Screens.slowness) },
                profile: { await showProfile() }))
    }

    @MainActor
    static func showProfile() async {
        navigation?.pushViewController(UIHostingController(rootView: Profile()), animated: true)
    }

    @MainActor
    static func showCheckout(slowness: Double = 0) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let checkout = CheckoutViewController()
            checkout.slowness = slowness
            checkout.appeared = { continuation.resume() }
            navigation?.pushViewController(checkout, animated: false)
        }
    }
}
#else
import Foundation

@main
enum NotOnThisPlatform {
    static func main() {
        FileHandle.standardError.write(Data("the iOS test app only runs on the simulator (e2e/ios-simulator.sh)\n".utf8))
        exit(64)
    }
}
#endif
