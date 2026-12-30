@_spi(Testing) import Fita
import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The device traces with the real iOS (`e2e/ios-simulator.sh traces` and `starts`), against the stand-in for Fita
/// (`e2e/fake_fita.py`), which asks for all of them. The app looks at them in `beforeSend`, the last step before the
/// send queue.
extension Scenario {
    /// What the traces step does on the screen, each one its own way in UIKit.
    public struct Screens: Sendable {
        /// Pushes `checkout`, which takes `slowness` seconds to load.
        public let checkout: @Sendable () async -> Void
        /// Pushes a SwiftUI screen with `.fitaScreen("profile")`.
        public let profile: @Sendable () async -> Void
        /// How long `checkout` takes to load.
        public static let slowness = 0.3

        /// The two screens.
        public init(checkout: @escaping @Sendable () async -> Void, profile: @escaping @Sendable () async -> Void) {
            self.checkout = checkout
            self.profile = profile
        }
    }

    struct Seen: Sendable {
        let name: String
        let page: String
        /// The status, or why there was no answer.
        let result: String
    }

    final class Spans: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [Seen] = []

        func add(_ span: Seen) {
            lock.lock()
            defer { lock.unlock() }
            list.append(span)
        }

        var all: [Seen] {
            lock.lock()
            defer { lock.unlock() }
            return list
        }
    }

    static let spans = Spans()

    /// Turns the SDK on with somebody looking at the traces: in `starts`, a file, because the app is opened many times.
    static func startWithTraces(_ command: String) {
        let file = directory.deletingLastPathComponent().appendingPathComponent("fita-starts.txt")
        Fita.start(key: environment["FITA_PUBLIC_KEY"]) { o in
            o.host = environment["FITA_HOST"]
            o.release = run
            o.service = "traces"
            o.directory = directory
            o.captureHangs = false
            o.tracePropagationTargets = ["localhost"]
            o.beforeSend = { item in
                guard item.kind == .span, let name = item.data["name"] as? String else { return item }
                let attributes = item.data["attributes"] as? [String: Any] ?? [:]
                let result = attributes["http.response.status_code"] ?? attributes["error.type"] ?? ""
                spans.add(Seen(name: name, page: attributes["fita.page"] as? String ?? "", result: "\(result)"))
                if command == "starts", name.hasPrefix("app.start") {
                    let before = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                    try? (before + name + "\n").write(to: file, atomically: true, encoding: .utf8)
                }
                return item
            }
        }
    }

    /// The whole list of what the traces step sends: nothing else may come out.
    public static func traces(_ screens: Screens) async -> Int32 {
        await screens.checkout()
        await request("https://fita-nobody.invalid/cart/8123?token=must-not-leak")
        await request("http://127.0.0.1:1/pay")
        // the stand-in for Fita by another name, so that it is not the SDK's own address
        let port = environment["FITA_HOST"].flatMap(URL.init(string:))?.port ?? 80
        await request("http://localhost:\(port)/orders/8123?token=must-not-leak")
        await photo("http://localhost:\(port)/photos/7?token=must-not-leak")
        await screens.profile()
        // nobody turns the SDK off in the middle of a drawing, which takes seconds on a loaded machine
        for _ in 0..<100 where !spans.all.contains(where: { $0.name == "screen /profile" }) {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        // and nothing else may come after it
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        problems.expect("close", await Fita.close(timeout: 10), true)

        let got = spans.all.map { "\($0.name) | \($0.page) | \($0.result)" }.sorted()
        // the stand-in for Fita answers 202
        let expected = [
            "app.start cold |  | ", "screen /checkout | /checkout | ", "screen /profile | /profile | ", "GET /cart/8123 | /checkout | dns",
            "GET /pay | /checkout | network", "GET /orders/8123 | /checkout | 202", "GET /photos/7 | /checkout | 202",
        ]
        problems.expect("the device traces", got, expected.sorted())
        return finish()
    }

    /// The `async` way, which the SDK sees but cannot put the header in: the app does.
    private static func photo(_ address: String) async {
        #if canImport(UIKit)
        guard let url = URL(string: address) else { return }
        var request = URLRequest(url: url)
        request.setValue(Fita.traceparent(for: url), forHTTPHeaderField: "traceparent")
        _ = try? await URLSession.shared.data(for: request)
        try? await Task.sleep(nanoseconds: 200_000_000)
        #endif
    }

    private static func request(_ address: String) async {
        guard let url = URL(string: address) else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            URLSession.shared.dataTask(with: url) { _, _, _ in continuation.resume() }.resume()
        }
        // iOS says the task ended after it calls whoever was waiting
        try? await Task.sleep(nanoseconds: 200_000_000)
    }
}
