import Foundation
import XCTest

@testable import Fita

/// The repository's `contract/` folder, or `nil` outside it (in the read-only mirror, which does not have it).
/// With `FITA_CONTRACT=required` (the CI), its absence fails the test instead of skipping it.
func contract(_ name: String) throws -> JSON {
    var folder = URL(fileURLWithPath: #filePath)
    for _ in 0..<4 { folder.deleteLastPathComponent() }
    let file = folder.appendingPathComponent("contract").appendingPathComponent(name)
    guard let data = FileManager.default.contents(atPath: file.path) else {
        if ProcessInfo.processInfo.environment["FITA_CONTRACT"] == "required" {
            XCTFail("no \(file.path), and FITA_CONTRACT=required")
        }
        throw XCTSkip("no contract/ folder (outside the fita-sdk repository)")
    }
    guard let json = JSON.parse(data) else {
        XCTFail("\(name) is not JSON")
        throw XCTSkip("unreadable contract")
    }
    return json
}

/// A request that the tests read later.
struct Sent: Sendable {
    let method: String
    let url: String
    let headers: [String: String]
    let body: String

    var path: String { URL(string: url)?.path ?? "" }
    var json: JSON? { JSON.parse(body) }
    var items: [JSON] { json?.array ?? [] }

    /// The event inside a Sentry envelope (the third line).
    var envelopeEvent: JSON? {
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count >= 3 else { return nil }
        return JSON.parse(String(lines[2]))
    }
}

/// The fake transport: keeps what the SDK sent and answers what the test tells it to.
final class FakeTransport: Transport, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [Sent] = []
    /// The answer for each path; without one, `202 {}`.
    private var answers: [String: SendResult] = [:]
    var flags: [String: (String, String)] = [:]
    /// How long the flags take to arrive: a `flag` right after `start` sees the fallback.
    var flagsDelay: TimeInterval = 0.1

    func answer(_ path: String, _ result: SendResult) {
        lock.lock()
        answers[path] = result
        lock.unlock()
    }

    func send(_ request: Outgoing, completion: @escaping @Sendable (SendResult) -> Void) {
        lock.lock()
        sent.append(
            Sent(
                method: request.method, url: request.url.absoluteString, headers: request.headers,
                body: String(decoding: request.body, as: UTF8.self)))
        let path = request.url.path
        var result = answers[path] ?? .ok(Data("{}".utf8))
        if path == "/v1/flags", answers[path] == nil {
            let answers = flags.sorted { $0.key < $1.key }.map { name, answer -> (String, JSON) in
                (name, .object([("variant", .string(answer.0)), ("value", .string(answer.1))]))
            }
            let body = JSON.object([("flags", .object(answers))])
            result = .ok(Data(body.text.utf8))
        }
        lock.unlock()
        let answer = result
        let delay = path == "/v1/flags" ? flagsDelay : 0
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { completion(answer) }
    }

    var all: [Sent] {
        lock.lock()
        defer { lock.unlock() }
        return sent
    }

    func to(_ path: String) -> [Sent] {
        all.filter { $0.path == path }
    }

    func reset() {
        lock.lock()
        sent = []
        lock.unlock()
    }
}

/// The fake console.
final class Console: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    var sink: @Sendable (String) -> Void {
        { line in
            self.lock.lock()
            self.lines.append(line)
            self.lock.unlock()
        }
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}

/// The fake clock, which the test moves.
final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date()) { current = start }

    var now: @Sendable () -> Date {
        {
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.current
        }
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

let publicKey = "fita_br_pub_test1234567890"
let secretKey = "fita_br_sec_test1234567890"

func temporaryFolder() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("fita-test-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// A client with a fake transport, console and folder, without the platform hooks.
func makeClient(
    transport: FakeTransport = FakeTransport(), console: Console = Console(), clock: Clock? = nil,
    environment: [String: String] = [:], change: (inout Client.Dependencies) -> Void = { _ in }
) -> Client {
    var deps = Client.Dependencies()
    deps.transport = transport
    deps.console = console.sink
    if let clock {
        deps.now = clock.now
        deps.ticks = { clock.now().timeIntervalSince1970 * 1000 }
    }
    deps.environment = environment
    deps.platform = false
    change(&deps)
    return Client(deps)
}

func options(_ folder: URL, _ change: (inout FitaOptions) -> Void = { _ in }) -> FitaOptions {
    var o = FitaOptions()
    o.directory = folder
    o.host = "http://127.0.0.1:9"
    o.release = "1.0.0"
    o.service = "test"
    // the signals belong to the whole process: only the crash test turns them on
    o.captureCrashes = false
    change(&o)
    return o
}

/// Waits for `condition` to become true, for up to `seconds`: plenty, because the CI's Mac stops for seconds, and it
/// returns as soon as it is true.
func eventually(_ seconds: TimeInterval = 60, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.02)
    }
    return condition()
}

/// How the cost of a search is measured (`cost_growth_about`, in `contract/driver_text.json`): the time of the whole text
/// against the time of a part of it. A slow machine passes, and a quadratic rule does not.
struct Growth {
    /// The one of the contract.
    var part = 4
    var tries = 5
    var maxRatio = 8.0
    /// In milliseconds, for one run: more than this, it hangs.
    var maxTime = 5000.0

    /// A text in repeated pieces, with a part of its repetitions.
    static func build(_ pieces: [(String, Int)], part: Int = 1) -> String {
        pieces.map { String(repeating: $0, count: max(1, $1 / part)) }.joined()
    }

    /// How many times longer it takes with the whole text. It measures again until it is within the limit.
    func ratio(_ pieces: [(String, Int)], _ run: (String) -> Void) -> Double {
        let whole = Growth.build(pieces)
        let few = Growth.build(pieces, part: part)
        var ratio = Double.infinity
        for _ in 0..<tries where ratio > maxRatio {
            let short = time { run(few) }
            let long = time { run(whole) }
            if long > maxTime { return .infinity }
            ratio = min(ratio, long / short)
        }
        return ratio
    }

    /// The best time of one run, each measure with enough of them for the clock to see.
    private func time(_ run: () -> Void) -> Double {
        (0..<tries).map { _ in
            let start = DispatchTime.now().uptimeNanoseconds
            var runs = 0.0
            var spent = 0.0
            while spent < 1 {
                run()
                runs += 1
                spent = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            }
            return spent / runs
        }.min() ?? .infinity
    }
}
