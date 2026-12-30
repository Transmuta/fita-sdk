import Foundation
import XCTest

@testable import Fita

/// The cases in `contract/` about the user, the errors, the burst cap and the sending.
final class BehaviorContractTests: XCTestCase {
    private func person(_ item: JSON) -> Scope.Person? {
        let traits = item["traits"]
        return Scope.Person(
            id: item["id"]?.string, email: traits?["email"]?.string, company: traits?["company"]?.string,
            properties: traits?["properties"]?.toAny() as? [String: Any])
    }

    /// The device of a request is the server's: here, it is always `app`.
    func testWhatDecidesAFlag() async throws {
        let cases = (try contract("person.json")["contexts"]?.array ?? []).filter { $0["id"]?.string != nil && $0["request_device"] == nil }
        XCTAssertGreaterThanOrEqual(cases.count, 3)
        for item in cases {
            let name = item["name"]?.string ?? ""
            let transport = FakeTransport()
            transport.flagsDelay = 0
            let client = makeClient(transport: transport)
            client.start(key: publicKey, options: options(temporaryFolder()))
            let traits = item["traits"]
            client.identify(
                item["id"]?.string, email: traits?["email"]?.string, company: traits?["company"]?.string,
                properties: traits?["properties"]?.toAny() as? [String: Any])
            let context = try XCTUnwrap(transport.to("/v1/flags").last?.json?["context"], name)
            XCTAssertEqual(context["device"], .string("app"), name)
            let expected = try XCTUnwrap(item["expected"]).setting("device", .string("app"))
            XCTAssertEqual(context, expected, name)
        }
    }

    func testWhoIsNobody() throws {
        let cases = try contract("person.json")["ids"]?.array ?? []
        XCTAssertGreaterThanOrEqual(cases.count, 9)
        for item in cases {
            // in Swift, the app turns its number into text
            let id = item["id"]?.string ?? item["id"]?.number.map { String(Int($0)) }
            XCTAssertEqual(Scope.Person(id: id)?.id, item["expected"]?.string, item["name"]?.string ?? "")
        }
        let nobody: Int? = nil
        XCTAssertNil(Scope.Person(id: "\(nobody as Any)"), "a nil written in a text")
        XCTAssertNil(Scope.Person(id: String(describing: nobody)))
    }

    func testWhatIsKeptOfTheUser() async throws {
        let cases = try contract("person.json")["kept"]?.array ?? []
        XCTAssertGreaterThanOrEqual(cases.count, 4)
        for item in cases {
            let name = item["name"]?.string ?? ""
            let transport = FakeTransport()
            let client = makeClient(transport: transport)
            client.start(
                key: publicKey,
                options: options(temporaryFolder()) { $0.keepProperties = (item["keep_properties"]?.array ?? []).compactMap(\.string) })
            let traits = item["traits"]
            client.identify(
                "u1", email: traits?["email"]?.string, company: traits?["company"]?.string,
                properties: traits?["properties"]?.toAny() as? [String: Any])
            _ = await client.flush(timeout: 60)
            // masking the email is Fita's; the SDK sends it
            XCTAssertEqual(transport.to("/v1/events").first?.items.first?["traits"], item["expected"], name)
        }
    }

    func testBurst() throws {
        let file = try contract("burst.json")
        XCTAssertEqual(file["default"]?["max"]?.number, Double(FitaBurst().max))
        XCTAssertEqual(file["default"]?["period_ms"]?.number, FitaBurst().period * 1000)
        let cases = file["cases"]?.array ?? []
        XCTAssertGreaterThanOrEqual(cases.count, 9)
        for item in cases {
            let name = item["name"]?.string ?? ""
            let limits = item["limits"]
            var burst = Burst(
                FitaBurst(max: Int(limits?["max"]?.number ?? 0), period: (limits?["period_ms"]?.number ?? 0) / 1000))
            var kept: [Int] = []
            var summaries: [String] = []
            var flushAt = item["flush_at"]?.number
            func flush() {
                flushAt = nil
                let dropped = burst.drain()
                if dropped > 0 { summaries.append("flush:\(dropped)") }
            }
            for (i, at) in (item["logs"]?.array ?? []).compactMap(\.number).enumerated() {
                if let due = flushAt, at > due { flush() }
                let level = item["levels"]?.array?[i].string ?? "info"
                let verdict = burst.admit(Date(timeIntervalSince1970: at / 1000), high: ["warn", "error"].contains(level))
                if verdict.summary > 0 { summaries.append("\(i):\(verdict.summary)") }
                if verdict.keep { kept.append(i) }
            }
            if flushAt != nil { flush() }
            XCTAssertEqual(kept, (item["kept"]?.array ?? []).compactMap { $0.number.map { Int($0) } }, name)
            let expected = (item["summaries"]?.array ?? []).map { summary -> String in
                let before = summary["before"]?.string ?? String(Int(summary["before"]?.number ?? -1))
                return "\(before):\(Int(summary["dropped"]?.number ?? 0))"
            }
            XCTAssertEqual(summaries, expected, name)
        }
    }

    func testIgnoredErrors() throws {
        let cases = try contract("ignore_errors.json")["cases"]?.array ?? []
        XCTAssertGreaterThanOrEqual(cases.count, 7)
        for item in cases {
            let patterns = item["patterns"]?.array ?? []
            let ignored = IgnoredErrors(patterns.compactMap(\.string), patterns.compactMap { $0["regex"]?.string })
            let seen = ignored.match(type: item["error"]?["type"]?.string ?? "", message: item["error"]?["message"]?.string ?? "")
            XCTAssertEqual(seen, item["ignored"]?.bool, item["name"]?.string ?? "")
        }
    }

    /// An error with the fields of a case, as if its type had them.
    private struct Carrier: CustomNSError, CustomReflectable, @unchecked Sendable {
        let fields: [String: Any]
        let cause: Error?
        var errorUserInfo: [String: Any] { cause.map { [NSUnderlyingErrorKey: $0] } ?? [:] }
        var customMirror: Mirror {
            Mirror(self, children: fields.map { (label: Optional($0.key), value: $0.value) }, displayStyle: .struct)
        }
    }

    func testErrorDetails() throws {
        let cases = try contract("error_details.json")["cases"]?.array ?? []
        XCTAssertGreaterThanOrEqual(cases.count, 5)
        for item in cases {
            var error: Error?
            for link in (item["chain"]?.array ?? []).reversed() {
                error = Carrier(fields: link.toAny() as? [String: Any] ?? [:], cause: error)
            }
            let details = Dictionary(uniqueKeysWithValues: ErrorReport.allDetails(try XCTUnwrap(error)))
            let expected = Dictionary(uniqueKeysWithValues: item["expected"]?.members ?? [])
            XCTAssertEqual(details, expected, item["name"]?.string ?? "")
        }
    }

    func testErrorsInsideAGroup() throws {
        let file = try contract("error_details.json")
        XCTAssertEqual(file["max_errors"]?.number, Double(ErrorReport.maxValues))
        let groups = file["groups"]?.array ?? []
        XCTAssertGreaterThanOrEqual(groups.count, 2)
        for item in groups {
            let inner = (item["errors"]?.array ?? []).map {
                NSError(domain: "inner", code: 1, userInfo: [NSLocalizedDescriptionKey: $0.string ?? ""])
            }
            var info: [String: Any] = [ErrorReport.multipleErrorsKey: inner]
            if let message = item["message"]?.string, !message.isEmpty { info[NSLocalizedDescriptionKey] = message }
            XCTAssertEqual(
                messages(NSError(domain: "group", code: 2, userInfo: info)), (item["expected"]?.array ?? []).map(\.string),
                item["name"]?.string ?? "")
        }
        XCTAssertTrue(messages(nil)[0]?.hasPrefix(file["nothing"]?.string ?? "?") ?? false)
    }

    private func messages(_ error: Error?) -> [String?] {
        ErrorReport.values(error, addresses: [], images: [], handled: true, mechanism: "generic").map { $0["value"]?.string }
    }

    /// The burst of errors of the contract, with the time a device's 4 requests take instead of a server's 20.
    func testABurstOfErrorsGoesFourAtATime() async throws {
        let file = try contract("sending.json")
        let atOnce = Int(try XCTUnwrap(file["errors_at_once_device"]?.number))
        XCTAssertEqual(Lane.errorsAtOnce, atOnce)
        let count = Int(try XCTUnwrap(file["case"]?["errors"]?.number))
        let slow = SlowTransport(answer: 0.1)
        var deps = Client.Dependencies()
        deps.transport = slow
        deps.environment = [:]
        deps.platform = false
        let client = Client(deps)
        client.start(key: publicKey, options: options(temporaryFolder()) { $0.captureCrashes = false })
        for i in 0..<count { _ = client.captureError(NSError(domain: "shop", code: i), nil) }
        let started = Date()
        let done = await client.close(timeout: 60)
        XCTAssertTrue(done)
        XCTAssertEqual(slow.errors, count)
        XCTAssertEqual(slow.most, atOnce)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.1 * Double(count), "one at a time would take this long")
    }
}

/// Answers each error after a while, and counts how many were waiting at the same time.
private final class SlowTransport: Transport, @unchecked Sendable {
    private let answer: TimeInterval
    private let lock = NSLock()
    private var waiting = 0
    private var state = (errors: 0, most: 0)

    init(answer: TimeInterval) { self.answer = answer }

    var errors: Int { lock.withLock { state.errors } }
    var most: Int { lock.withLock { state.most } }

    func send(_ request: Outgoing, completion: @escaping @Sendable (SendResult) -> Void) {
        guard request.url.path == "/api/1/envelope" else { return completion(.ok(Data("{}".utf8))) }
        lock.withLock {
            waiting += 1
            state = (state.errors + 1, max(state.most, waiting))
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + answer) {
            self.lock.withLock { self.waiting -= 1 }
            completion(.ok(Data()))
        }
    }
}
