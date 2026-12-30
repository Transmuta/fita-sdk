// The bridge between the Objective-C++ module and Fita's iOS SDK, in Swift: the native SDK is started by
// FitaBridge, only for crashes (signals and Objective-C exceptions) and app hangs, without Analytics, device
// id, flags or screens. The Analytics, the visit, the flags and the queue belong to the JavaScript SDK, and
// the device does not show up twice; JavaScript passes the user, the variants and the screen through scope,
// and the crash arrives with them.
import Fita
import Foundation

@objc(FitaNativeBridge)
public final class FitaNativeBridge: NSObject {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var person: String?
    private nonisolated(unsafe) static var flags: [String: String] = [:]
    private nonisolated(unsafe) static var screen: String?

    /// `crashes`: `false` when the SDK is on only for the session recording.
    @objc public static func start(
        key: String, host: String, env: String, service: String, release: String?, crashes: Bool
    ) -> Bool {
        var o = FitaOptions()
        o.captureCrashes = crashes
        o.captureHangs = crashes
        o.host = host
        o.env = env
        o.service = service.isEmpty ? nil : service
        o.release = release
        o.beforeSend = { item in
            guard item.kind == .error else { return nil }
            // the JavaScript error that brought the app down becomes an RCTFatalException on iOS: the JavaScript
            // SDK has already sent it, with its own stack
            if let exception = item.data["exception"] as? [String: Any],
               let values = exception["values"] as? [Any],
               let last = values.last as? [String: Any],
               let type = last["type"] as? String,
               type.hasPrefix("RCTFatalException") {
                return nil
            }
            return item
        }
        FitaBridge.start(key: key, options: o)
        share()
        return true
    }

    @objc public static func identify(_ personId: String) {
        lock.lock()
        person = personId.isEmpty ? nil : personId
        lock.unlock()
        share()
    }

    /// The variants (`flag.<name>`) and the screen (`screen`) JavaScript saw, in `{"tags": {...}}`.
    @objc public static func setContext(_ context: String) {
        guard let data = context.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tags = object["tags"] as? [String: Any] else { return }
        var next: [String: String] = [:]
        var current: String?
        for (key, value) in tags.prefix(100) {
            guard let text = value as? String else { continue }
            if key.hasPrefix("flag."), key.count > 5 {
                next[String(key.dropFirst(5))] = text
            } else if key == "screen" {
                current = text
            }
        }
        lock.lock()
        flags = next
        screen = current
        lock.unlock()
        share()
    }

    private static func share() {
        lock.lock()
        let (p, f, s) = (person, flags, screen)
        lock.unlock()
        FitaBridge.scope(userId: p, flags: f, screen: s)
    }

    @objc public static func close() {
        Task { _ = await Fita.close(timeout: 2) }
    }
}
