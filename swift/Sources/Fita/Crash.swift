import FitaCrash
import Foundation

/// The crash: recorded on the device at the moment the app dies, and sent on the next launch.
///
/// At the moment of the crash there is no way to build JSON or use the network. So, while the app runs, the SDK
/// leaves ready in a folder (`<folder>/crash`):
///   - `scope.json`: who the user is, the variants read, the version and the device, written again at each
///     change;
///   - `images.json`: the loaded images, with the address and the UUID, for the stack to be translated by the
///     dSYM later.
///
/// And, when it dies, it writes one of these:
///   - `exception.json`: the Objective-C exception nobody handled (the type, the message and the stack of
///     where it was raised), written by Swift, because the app is still standing;
///   - `signal.txt`: the signal (`SIGSEGV`, `SIGABRT`, the `SIGTRAP` of `fatalError`…), written in C inside
///     the signal itself, in a file opened beforehand (`FitaCrash.h`).
///
/// An exception ends in a `SIGABRT`, which is also recorded: when there are both, the exception applies, because
/// it says more.
final class CrashStore: @unchecked Sendable {
    let folder: URL
    private let lock = NSLock()
    private var installed = false

    /// The `mechanism` of the Objective-C exception nobody handled.
    private static let mechanism = "nsexception"
    private static let maxAttempts = 3

    init(folder: URL) {
        self.folder = folder.appendingPathComponent("crash", isDirectory: true)
        try? FileManager.default.createDirectory(at: self.folder, withIntermediateDirectories: true)
    }

    private var scopeFile: URL { folder.appendingPathComponent("scope.json") }
    private var imagesFile: URL { folder.appendingPathComponent("images.json") }
    private var exceptionFile: URL { folder.appendingPathComponent("exception.json") }
    private var signalFile: URL { folder.appendingPathComponent("signal.txt") }
    /// One byte per launch that tried to send the crash.
    private var attemptsFile: URL { folder.appendingPathComponent("attempts.txt") }

    // MARK: - The next launch

    /// The id of the event of the previous run's crash, or `nil` if the app did not crash. It comes from what was
    /// recorded: read again, the same crash has the same id, and whoever sends it knows whether it is already in the
    /// queue.
    func pendingId() -> String? {
        [exceptionFile, signalFile].lazy
            .compactMap { FileManager.default.contents(atPath: $0.path) }.first { !$0.isEmpty }
            .map(ErrorReport.eventId(of:))
    }

    /// The previous run's crash, as a Sentry event. `nil` if what was recorded cannot be read. The files stay until
    /// `discard`.
    func event(id: String, sdk: JSON, now: Date = Date()) -> JSON? {
        let images = (JSONFile.read(imagesFile)?.array ?? []).compactMap(ErrorReport.Image.init(json:))
        guard let crash = exception(images) ?? signal(images) else { return nil }
        return ErrorReport.event(
            id: id, time: crash.time ?? now.timeIntervalSince1970, level: "fatal", values: [crash.value],
            scope: JSONFile.read(scopeFile) ?? .object([]), sdk: sdk, images: images, stack: crash.stack
        )
    }

    /// Counts one more launch that tries to send the crash. `false` after 3: whatever closes the app in the middle of
    /// the attempt (a `beforeSend` that breaks on this event) cannot close it on every launch.
    func beginAttempt() -> Bool {
        let before = FileManager.default.contents(atPath: attemptsFile.path)?.count ?? 0
        try? Data(repeating: 0x2E, count: before + 1).write(to: attemptsFile)
        return before < CrashStore.maxAttempts
    }

    /// Deletes the crash. The signal first: the id comes from the exception, and the exception alone still gives the same.
    func discard() {
        for file in [signalFile, exceptionFile, attemptsFile] { try? FileManager.default.removeItem(at: file) }
    }

    private typealias Crashed = (value: JSON, time: Double?, stack: [UInt])

    private func exception(_ images: [ErrorReport.Image]) -> Crashed? {
        guard let saved = JSONFile.read(exceptionFile), let type = saved["type"]?.string else { return nil }
        let stack = (saved["frames"]?.array ?? []).compactMap { $0.string.flatMap(ErrorReport.Image.parseHex).map { UInt($0) } }
        let value = ErrorReport.decorate(
            .object([("type", .string(type)), ("value", .string(saved["value"]?.string ?? ""))]),
            addresses: stack, images: images, handled: false, mechanism: saved["mechanism"]?.string ?? CrashStore.mechanism
        )
        return (value, saved["time"]?.number, stack)
    }

    private func signal(_ images: [ErrorReport.Image]) -> Crashed? {
        guard let record = CrashStore.parseSignal(signalFile) else { return nil }
        let name = CrashStore.signalName(record.signal)
        let value = ErrorReport.decorate(
            .object([("type", .string(name)), ("value", .string(record.message ?? "the app closed on signal \(name)"))]),
            addresses: record.frames, images: images, handled: false, mechanism: "signal",
            meta: .object([
                (
                    "signal",
                    .object([
                        ("number", .int(Int64(record.signal))), ("code", .int(Int64(record.code))), ("name", .string(name)),
                    ])
                )
            ])
        )
        return (value, record.time, record.frames)
    }

    struct SignalRecord: Equatable {
        var signal: Int32 = 0
        var code: Int32 = 0
        var time: Double?
        var frames: [UInt] = []
        var message: String?
    }

    /// The text record that C writes inside the signal. A record cut in the middle (the app died while it was
    /// writing) counts up to where it got.
    static func parseSignal(_ url: URL) -> SignalRecord? {
        guard let data = FileManager.default.contents(atPath: url.path), !data.isEmpty else { return nil }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true)
        guard lines.first == "fita-crash 1" else { return nil }
        var record = SignalRecord()
        var sawSignal = false
        for line in lines.dropFirst() {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard let field = parts.first else { continue }
            let value = parts.count > 1 ? String(parts[1]) : ""
            switch field {
            case "signal":
                if let number = Int32(value) {
                    record.signal = number
                    sawSignal = true
                }
            case "code": record.code = Int32(value) ?? 0
            case "time": record.time = Double(value)
            case "frame": if let address = ErrorReport.Image.parseHex(value) { record.frames.append(UInt(address)) }
            case "message": record.message = String(value.prefix(1024))
            default: break
            }
        }
        return sawSignal ? record : nil
    }

    static func signalName(_ number: Int32) -> String {
        switch number {
        case SIGABRT: return "SIGABRT"
        case SIGBUS: return "SIGBUS"
        case SIGFPE: return "SIGFPE"
        case SIGILL: return "SIGILL"
        case SIGSEGV: return "SIGSEGV"
        case SIGTRAP: return "SIGTRAP"
        case SIGSYS: return "SIGSYS"
        default: return "SIG\(number)"
        }
    }

    // MARK: - While the app runs

    /// Turns on the signals and leaves the images recorded. `true` if it did.
    @discardableResult
    func install() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if installed { return true }
        let images = ErrorReport.loadedImages()
        JSONFile.write(.array(images.map(\.json)), to: imagesFile)
        guard fita_crash_install(signalFile.path) == 0 else { return false }
        installed = true
        return true
    }

    func uninstall() {
        lock.lock()
        defer { lock.unlock() }
        guard installed else { return }
        fita_crash_uninstall()
        installed = false
    }

    /// Who the user is, the variants and the device now, for the crash to go out with them.
    func saveScope(_ scope: JSON) {
        JSONFile.write(scope, to: scopeFile)
    }

    /// The exception nobody handled, recorded on the spot (the app is still standing).
    func recordUncaught(type: String, value: String, addresses: [UInt], now: Date = Date()) {
        let exception = JSON.object([
            ("type", .string(type)),
            ("value", .string(value)),
            ("mechanism", .string(CrashStore.mechanism)),
            ("time", .double(now.timeIntervalSince1970)),
            ("frames", .array(addresses.prefix(ErrorReport.maxFrames).map { .string(ErrorReport.hex($0)) })),
        ])
        JSONFile.write(exception, to: exceptionFile)
    }
}
