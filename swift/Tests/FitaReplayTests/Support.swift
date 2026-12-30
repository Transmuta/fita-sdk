import Foundation
import XCTest

@testable import Fita
@testable import FitaReplay

/// `contract/device_replay.json`, or `nil` outside the fita-sdk repository, as in the tests of `Fita`.
func contract() throws -> JSON {
    var folder = URL(fileURLWithPath: #filePath)
    for _ in 0..<4 { folder.deleteLastPathComponent() }
    let file = folder.appendingPathComponent("contract/device_replay.json")
    guard let data = FileManager.default.contents(atPath: file.path) else {
        if ProcessInfo.processInfo.environment["FITA_CONTRACT"] == "required" { XCTFail("no \(file.path), and FITA_CONTRACT=required") }
        throw XCTSkip("no contract/ folder (outside the fita-sdk repository)")
    }
    return try XCTUnwrap(JSON.parse(data))
}

/// The SDK's side of the recording: keeps what leaves.
final class FakeLink: ReplayLink {
    struct State {
        var sent: [JSON] = []
        var saved: JSON?
        var wifiOnly: Bool?
        var settled = 0
        var warnings: [String] = []
    }

    let state = Locked(State())
    let personId = ""
    let env = "production"
    let os: String
    let meter = Meter()

    init(os: String = "iOS") {
        self.os = os
    }

    var sent: [JSON] { state.withLock { $0.sent } }
    /// The number of the chunk, of the view, and the screen.
    var paths: [String] {
        sent.map {
            "\($0["seq"]?.number ?? -1) \($0["view"]?.number ?? -1) \($0["path"]?.string ?? "")".replacingOccurrences(of: ".0", with: "")
        }
    }

    func open(wifiOnly: Bool) { state.withLock { $0.wifiOnly = wifiOnly } }
    func send(_ chunk: JSON) { state.withLock { $0.sent.append(chunk) } }
    func settle() { state.withLock { $0.settled += 1 } }
    func saved() -> JSON? { state.withLock { $0.saved } }
    func save(_ next: JSON) { state.withLock { $0.saved = next } }
    func warn(_ topic: String, _ message: String) { state.withLock { $0.warnings.append(topic) } }
}

extension JSON {
    var events: [JSON] { self["events"]?.array ?? [] }

    /// What each event of a chunk is: size, page, frame, nav, click, rage or error.
    var kinds: [String] {
        events.map { event in
            switch event["type"]?.number {
            case 4: return "size"
            case 2: return "page"
            case 3: return "frame"
            default: return event["data"]?["payload"]?["kind"]?.string ?? "?"
            }
        }
    }

    var moment: Int64 { Int64(self["timestamp"]?.number ?? 0) }
}

/// What Fita answers.
func wanted(_ sample: Double, _ onError: Double = 0, _ more: [(String, JSON)] = []) -> JSON {
    .object([("enabled", .bool(true)), ("sample_rate", .double(sample)), ("on_error", .double(onError))] + more)
}

/// Waits for `condition`, and returns as soon as it is true.
func eventually(_ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(60)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return condition()
}
