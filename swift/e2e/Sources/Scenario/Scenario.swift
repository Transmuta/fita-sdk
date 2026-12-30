@_spi(Testing) import Fita
import FitaLogging
import Foundation
import Logging

/// The scenario of the end-to-end test on mobile (e2e/README.md, "On mobile"), the same in the Linux executable and
/// in the simulator app. It only uses what a customer's app has: the public key, the ingest host and the run in the
/// environment. Returns 0 only if every answer from the SDK is the expected one.
public enum Scenario {
    /// What changes between Linux and iOS: how the screen appears and how the app crashes.
    public struct Platform: Sendable {
        /// Shows the `checkout` screen, and returns once it has appeared.
        public let showScreen: @Sendable () async -> Void
        /// Crashes the app with this message.
        public let crash: @Sendable (String) -> Void

        /// The two things each platform does its own way.
        public init(showScreen: @escaping @Sendable () async -> Void, crash: @escaping @Sendable (String) -> Void) {
            self.showScreen = showScreen
            self.crash = crash
        }
    }

    /// An error of the app's, with the cause in `NSUnderlyingErrorKey`, as Foundation chains them.
    struct AppError: LocalizedError, CustomNSError {
        let message: String
        var cause: Error?

        var errorDescription: String? { message }
        var errorUserInfo: [String: Any] { cause.map { [NSUnderlyingErrorKey: $0] } ?? [:] }
    }

    static var environment: [String: String] { ProcessInfo.processInfo.environment }
    static var run: String { environment["FITA_RELEASE"] ?? "" }

    /// The SDK's folder: the one from the environment (on Linux), or the app's default (on the simulator).
    public static var directory: URL {
        if let folder = environment["FITA_E2E_DIR"], !folder.isEmpty { return URL(fileURLWithPath: folder) }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("sh.fita", isDirectory: true)
    }

    static func start() {
        Fita.start(key: environment["FITA_PUBLIC_KEY"]) { o in
            o.host = environment["FITA_HOST"]
            o.release = run
            o.service = "scenario"
            o.directory = directory
            o.tracePropagationTargets = ["api.shop.example"]
            o.keepProperties = ["plan"]
        }
    }

    /// What each step does before the app is on the screen, as a customer's app does: turning the SDK on. iOS says
    /// the app opened right after the launch ends, and an SDK turned on later does not hear it.
    public static func begin(_ command: String) {
        switch command {
        case "scenario":
            try? FileManager.default.removeItem(at: directory)
            // the log the app already has: swift-log, with Fita's handler
            LoggingSystem.bootstrap(Fita.logHandler)
            start()
            problems.expect("flag before the flags arrive", Fita.flag("new-checkout", fallback: false), false)
        case "crash":
            start()
        case "reopen":
            let crash = directory.appendingPathComponent("crash")
            let saved = ["exception.json", "signal.txt"].contains {
                ((try? FileManager.default.attributesOfItem(atPath: crash.appendingPathComponent($0).path))?[.size] as? NSNumber)?.intValue
                    ?? 0 > 0
            }
            problems.expect("the crash was kept on the device", saved, true)
            start()
        case "replay":
            try? FileManager.default.removeItem(at: directory)
            start()
        case "traces", "starts":
            try? FileManager.default.removeItem(at: directory)
            startWithTraces(command)
        default:
            break
        }
    }

    /// Runs the rest of a step of the test (`e2e/README.md`), after `begin`, and returns the exit code.
    public static func main(_ command: String, _ platform: Platform) async -> Int32 {
        switch command {
        case "scenario": return await scenario(platform)
        case "crash": return crash(platform)
        case "reopen": return await reopen()
        default:
            FileHandle.standardError.write(Data("usage: scenario|crash|reopen\n".utf8))
            return 64
        }
    }

    final class Problems: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []

        func expect<T: Equatable>(_ what: String, _ got: T, _ want: T) {
            guard got != want else { return }
            lock.lock()
            list.append("\(what): got \(got), expected \(want)")
            lock.unlock()
        }

        var all: [String] {
            lock.lock()
            defer { lock.unlock() }
            return list
        }
    }

    static let problems = Problems()

    static func finish() -> Int32 {
        if problems.all.isEmpty { return 0 }
        FileHandle.standardError.write(Data(("the scenario failed:\n" + problems.all.map { "  \($0)\n" }.joined()).utf8))
        return 2
    }

    static func scenario(_ platform: Platform) async -> Int32 {
        let logger = Logger(label: "shop")
        problems.expect("ready", await Fita.ready(timeout: 5), true)
        Fita.identify("u_4932", email: "ana@example.com", company: "Shop X", properties: ["plan": "pro", "seats": 3])
        problems.expect("ready after identify", await Fita.ready(timeout: 5), true)
        problems.expect("new-checkout", Fita.flag("new-checkout", fallback: false), true)
        problems.expect("internal-limit (not marked for mobile)", Fita.flag("internal-limit", fallback: false), false)

        await platform.showScreen()

        Fita.track("purchased", ["revenue": 129.9, "order": 88231])
        Fita.info("charging order", ["order": 88231, "password": "must-not-leak", "cpf": "529.982.247-25"])
        // the credential in the middle of the text, and a text built to hang a regular expression
        let before = DispatchTime.now().uptimeNanoseconds
        Fita.info("Bearer must-not-leak1 in /x?\(String(repeating: "key", count: 10_000)) a=1")
        let took = (DispatchTime.now().uptimeNanoseconds - before) / 1_000_000
        problems.expect("a 30 KB text does not hold up the app (\(took) ms)", took < 1000, true)
        let error = AppError(message: "gateway down \(run)", cause: AppError(message: "database timeout"))
        let id = Fita.captureError(error, ["order": 88231])
        problems.expect("error id", id.map { $0.count == 32 && $0.allSatisfy(\.isHexDigit) } ?? false, true)
        Fita.warn("retrying the charge", error)
        logger.info("order 88231 confirmed")

        // the traceparent for the app's API, with the device's mark
        let header = URL(string: "https://api.shop.example/order").flatMap(Fita.traceparent(for:)) ?? ""
        let marked = header.range(of: "^00-[0-9a-f]{32}-f17af17a[0-9a-f]{8}-01$", options: .regularExpression) != nil
        problems.expect("the traceparent with the device's mark", marked, true)

        problems.expect("close", await Fita.close(timeout: 10), true)
        return finish()
    }

    static func crash(_ platform: Platform) -> Int32 {
        platform.crash("unhandled crash \(run)")
        return 70
    }

    static func reopen() async -> Int32 {
        problems.expect("close", await Fita.close(timeout: 10), true)
        let queue = directory.appendingPathComponent("queue/errors")
        let left = (try? FileManager.default.contentsOfDirectory(atPath: queue.path)) ?? []
        problems.expect("the errors queue emptied", left, [])
        return finish()
    }
}
