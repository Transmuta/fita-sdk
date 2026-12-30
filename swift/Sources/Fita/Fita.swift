import Foundation

/// The Fita SDK for iOS (https://fita.sh/docs/sdk): logs, errors, Analytics and Flags, with the project's
/// **public** key.
///
/// ```swift
/// import Fita
///
/// @main struct ShopApp: App {
///     init() { Fita.start(key: "fita_br_pub_…") }
///     var body: some Scene { WindowGroup { RootView() } }
/// }
///
/// Fita.identify(user.id, email: user.email)
/// if Fita.flag("pix-installments", fallback: false) { showPixInstallments() }
/// Fita.track("purchased", ["revenue": 129.9, "order": 88231])
/// ```
///
/// No call throws or hangs the app: without `start`, with the wrong key or after `close`, they do nothing (only
/// flags keep answering, with the last answer). `Fita.init` does not exist because, in Swift, `init` is the
/// initializer: here it is `Fita.start(key:)`.
public enum Fita {
    /// The version of this SDK.
    public static let version = Client.version

    /// Turns the SDK on, once, in the `init` of the `App` or in `application(_:didFinishLaunchingWithOptions:)`.
    /// The environment variables `FITA_KEY`, `FITA_HOST`, `FITA_ENV`, `FITA_RELEASE`, `FITA_SERVICE`,
    /// `FITA_LOG_LEVEL` and `FITA_ENABLED` (the ones from the Xcode scheme, for example) win over the code.
    public static func start(key: String? = nil, options: FitaOptions = FitaOptions()) {
        Client.shared.start(key: key, options: options)
    }

    /// Turns the SDK on, adjusting the options in the block: `Fita.start(key: "…") { $0.env = "staging" }`.
    public static func start(key: String? = nil, configure: (inout FitaOptions) -> Void) {
        var options = FitaOptions()
        configure(&options)
        Client.shared.start(key: key, options: options)
    }

    // MARK: - Logs

    /// A development log, with the fields that help find the problem. In production, the default `logLevel` does not
    /// send it.
    public static func debug(_ message: String, _ fields: [String: Any]? = nil) {
        Client.shared.log(.debug, message, fields)
    }

    /// A log of what happened: `Fita.info("charging order", ["order": 88231])`.
    public static func info(_ message: String, _ fields: [String: Any]? = nil) {
        Client.shared.log(.info, message, fields)
    }

    /// A log of what is strange and still works.
    public static func warn(_ message: String, _ fields: [String: Any]? = nil) {
        Client.shared.log(.warn, message, fields)
    }

    /// A log of what failed. For a Swift `Error`, with the stack and the causes, use `captureError`.
    public static func error(_ message: String, _ fields: [String: Any]? = nil) {
        Client.shared.log(.error, message, fields)
    }

    /// A log of what is strange and still works, with the error in the `error` field: its type, message and causes.
    public static func warn(_ message: String, _ error: Error) {
        Client.shared.log(.warn, message, ["error": error])
    }

    /// A log of what failed, with the error in the `error` field: its type, message and causes. It does not open an
    /// issue in Errors: that is `captureError`.
    public static func error(_ message: String, _ error: Error) {
        Client.shared.log(.error, message, ["error": error])
    }

    // MARK: - Errors

    /// Sends a handled error, with the causes (`NSUnderlyingErrorKey`), the errors inside it
    /// (`NSMultipleUnderlyingErrorsKey`), its code and the stack of where it was called. Returns the event's id, or
    /// `nil` if the SDK is not on or the error is in `ignoreErrors`.
    @discardableResult
    public static func captureError(_ error: Error?, _ fields: [String: Any]? = nil) -> String? {
        Client.shared.captureError(error, fields)
    }

    // MARK: - The user and Analytics

    /// Says who the user is. The email arrives masked in Fita; the name never goes. Without an id (nobody signed in),
    /// it does nothing.
    ///
    /// `properties` are what flag rules by property read (`["plan": "pro"]`): a text, a number or a boolean each. Fita
    /// does not keep them, except the ones in `FitaOptions.keepProperties`.
    public static func identify(
        _ id: String?, email: String? = nil, company: String? = nil, properties: [String: Any]? = nil
    ) {
        Client.shared.identify(id, email: email, company: company, properties: properties)
    }

    /// An event of the app's own (`purchased`, `added_to_cart`). `revenue`, in reais, becomes revenue.
    public static func track(_ event: String, _ properties: [String: Any]? = nil) {
        Client.shared.track(event, properties)
    }

    /// A screen view, for where the SDK does not catch it by itself. `UIViewController` goes by itself, and in
    /// SwiftUI it is `.fitaScreen("checkout")`.
    public static func screen(_ name: String) {
        Client.shared.screen(name)
    }

    /// Releases (or holds again) Analytics and the device traces, when the app started with `consent = .pending`.
    /// Errors and logs always go out. `false` deletes the device traces not sent yet.
    public static func consent(_ granted: Bool) {
        Client.shared.consent(granted)
    }

    // MARK: - Flags

    /// On/off. Answers right away, with the user's flags already fetched; before them, the `fallback`.
    public static func flag(_ name: String, fallback: Bool) -> Bool {
        Client.shared.flag(name, fallback: fallback)
    }

    /// The variant (`"old"`, `"new"`) or the flag's configuration value; before it, the `fallback`.
    public static func variant(_ name: String, fallback: String) -> String {
        Client.shared.variant(name, fallback: fallback)
    }

    /// Waits for the user's flags to arrive, for up to `timeout` seconds. `true` if they arrived.
    @discardableResult
    public static func ready(timeout: TimeInterval = 1) async -> Bool {
        await Client.shared.ready(timeout: timeout)
    }

    // MARK: - Traces

    /// The `traceparent` header for a request to the app's API, if the address is in `tracePropagationTargets`.
    /// `URLSession` already carries it by itself in requests made with `dataTask`. The `async` methods, the uploads and the
    /// downloads need it: put it in the `URLRequest`, a new one for each request.
    public static func traceparent(for url: URL) -> String? {
        Client.shared.traceparent(for: url)
    }

    // MARK: - Sending and turning off

    /// Sends what is in the queue and waits, for up to `timeout` seconds. `true` if the queue emptied.
    @discardableResult
    public static func flush(timeout: TimeInterval = 2) async -> Bool {
        await Client.shared.flush(timeout: timeout)
    }

    /// `flush` and turns off. What was not sent stays on the device and goes on the next launch.
    @discardableResult
    public static func close(timeout: TimeInterval = 2) async -> Bool {
        await Client.shared.close(timeout: timeout)
    }
}

/// How the SDK works. Everything has a default; the most common is to change `env` and `release`.
public struct FitaOptions: Sendable {
    /// Another ingest host (a proxy, a collector). HTTPS only, except for `localhost`.
    public var host: String?
    /// The environment: `production` by default. In `development`, the SDK writes to the console what it would
    /// send, and does not send it.
    public var env: String?
    /// The app's version, which says "this error came back in 2.14.1". By default, `CFBundleShortVersionString+CFBundleVersion`.
    public var release: String?
    /// The app's name in the logs and in the errors. By default, the bundle id.
    public var service: String?
    /// `.pending` holds Analytics and the device traces until `Fita.consent(true)`. `.granted` by default.
    public var consent: FitaConsent = .granted
    /// The minimum level of the logs sent: `.info` in production, `.debug` elsewhere.
    public var logLevel: FitaLogLevel?
    /// How logs and events are gathered before a request: 1 s, 100 items or 60 KB by default.
    public var batch = FitaBatch()
    /// The cap on a loop that logs without stopping: 10,000 logs per 5 s by default. `.off` turns it off.
    public var burst = FitaBurst()
    /// Errors that never go to Fita: a text matches when it appears in the message or in `Type: message`, with the same
    /// case. It applies to the crashes too.
    public var ignoreErrors: [String] = []
    /// The same, with regular expressions (`^Timeout after \\d+ ms$`).
    public var ignoreErrorExpressions: [String] = []
    /// The names of the user's properties (`identify`) that Fita keeps and shows on their page. None by default: the
    /// others only decide flags.
    public var keepProperties: [String] = []
    /// What to hide besides what is hidden by default.
    public var redact = FitaRedact()
    /// Receives each item and returns it changed, or `nil` not to send it. Redaction runs afterwards.
    public var beforeSend: (@Sendable (FitaItem) -> FitaItem?)?
    /// Where the `traceparent` goes: the host of the app's API (`api.shop.example`, which also applies to the
    /// subdomains) or the start of the address (`https://api.shop.example/v1`). Empty by default: without a target,
    /// no request gets the header.
    public var tracePropagationTargets: [String] = []
    /// The same, with regular expressions over the whole address.
    public var tracePropagationExpressions: [String] = []
    /// Lets Fita turn the device traces on (the app's start, the screens until their first drawing and the requests),
    /// in the project's settings, where they are off by default. `false` keeps them off.
    public var traces = true
    /// Counts the `UIViewController` screens by itself. On by default.
    public var screens = true
    /// Sends the app's launch (`app.open`) and the startup time. On by default.
    public var appOpen = true
    /// Records the crash (signals and Objective-C exceptions) and sends it on the next launch. On by default.
    public var captureCrashes = true
    /// Sends the app hang (the main thread stuck) for more than `hangThreshold`. On by default.
    public var captureHangs = true
    /// How long the main thread can be stuck before it counts as a hang: 2 s.
    public var hangThreshold: TimeInterval = 2
    /// The folder of the queue and of the crash: `Library/Caches/sh.fita` by default.
    public var directory: URL?
    /// `false` turns everything off without removing the calls from the code.
    public var enabled = true
    /// Turned on by `FitaBridge.start`: only crashes and app hangs, without Analytics, flags or screens.
    var hybrid = false

    /// Everything at the default.
    public init() {}
}

/// The consent for Analytics and the device traces.
public enum FitaConsent: String, Sendable {
    /// Analytics and the device traces go out, and the device has a saved id.
    case granted
    /// Nothing from Analytics or the device traces goes out or is kept, until `Fita.consent(true)`.
    case pending
}

/// A log's level, from what matters least to what matters most. When the queue is full, `debug` goes first.
public enum FitaLogLevel: Int, Sendable, Comparable {
    case debug = 0
    case info = 1
    case warn = 2
    case error = 3

    var name: String {
        switch self {
        case .debug: return "debug"
        case .info: return "info"
        case .warn: return "warn"
        case .error: return "error"
        }
    }

    init?(name: String) {
        switch name.lowercased() {
        case "debug", "trace": self = .debug
        case "info", "notice": self = .info
        case "warn", "warning": self = .warn
        case "error", "critical", "fatal": self = .error
        default: return nil
        }
    }

    /// The order of the levels, from `debug` to `error`.
    public static func < (lhs: FitaLogLevel, rhs: FitaLogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// An item to send, as `beforeSend` receives it: the kind and the data in JSON (`[String: Any]`).
public struct FitaItem {
    /// The kind of the item.
    public enum Kind: String, Sendable {
        case log
        case error
        case event
        /// A device trace: `name` and `attributes`.
        case span
    }

    /// What is going out: a log, an error, an Analytics event or a device trace.
    public let kind: Kind
    /// The data as it goes to Fita, before redaction.
    public var data: [String: Any]

    /// An item built by the app. `beforeSend` receives one ready: just change `data`.
    public init(kind: Kind, data: [String: Any]) {
        self.kind = kind
        self.data = data
    }
}

// MARK: - For Fita's own packages

/// What Fita's own packages use: `FitaLogging` (the swift-log handler) and the SDKs that run on top of this one
/// (Flutter's, React Native's). It is not for the app.
public enum FitaBridge {
    /// Turns the SDK on only for what cannot be caught from outside iOS: crashes (signals and Objective-C
    /// exceptions) and app hangs. The outer SDK sends Analytics, the logs, the errors and the flags its own way;
    /// from here no event goes out, no device id is saved and no flags are fetched.
    public static func start(key: String?, options: FitaOptions = FitaOptions()) {
        Client.shared.start(key: key, options: onlyCrashes(options))
    }

    static func onlyCrashes(_ options: FitaOptions) -> FitaOptions {
        var o = options
        o.hybrid = true
        o.screens = false
        o.appOpen = false
        o.consent = .pending
        return o
    }

    /// Who the user is (`nil` before `identify`), the variants they saw and the current screen: what the crash and
    /// the app hang carry.
    public static func scope(userId: String?, flags: [String: String], screen: String?) {
        Client.shared.scope(userId: userId, flags: flags, screen: screen)
    }

    /// The outer SDK's visit, for the session recording (`FitaReplay`) to be of the same one: on each change, with when it
    /// started, in ms since 1970. A `nil` visitor, without consent: nothing is recorded, and what was waiting is deleted.
    @_spi(Fita)
    public static func visit(visitorId: String?, sessionId: String, startedAt: Double) {
        Client.shared.visit(visitorId, session: sessionId, startedAt: startedAt)
    }

    /// An error of the outer SDK's, with the place in the code (`cart.ts:42`), for the recording to mark. It is not sent
    /// from here.
    @_spi(Fita)
    public static func failed(_ message: String, where place: String) {
        Client.shared.failed(message, where: place)
    }

    /// Hands the session recording over to what `make` creates. `false` with the SDK off, or when nothing is sent.
    package static func onReplay(_ make: (any ReplayLink) -> any ReplayListener) -> Bool {
        Client.shared.onReplay(make)
    }

    /// A log that came from another logging system, with its name in `logger`. What the app writes from inside
    /// `beforeSend` does not come back here.
    public static func log(level: FitaLogLevel, message: String, fields: [String: Any]?, logger: String) {
        Client.shared.log(level, message, fields, origin: logger)
    }
}

extension Fita {
    /// Records an exception nobody handled, down the same path as the Objective-C hook. Only for the end-to-end
    /// test outside Apple, where there is no `NSException`: the test app calls here and then `abort()`.
    @_spi(Testing)
    public static func recordUncaughtException(type: String, reason: String) {
        Client.shared.recordUncaught(type: type, value: reason, addresses: ErrorReport.currentStack(skip: 1))
    }
}
