import Foundation
import XCTest

@testable import Fita

/// The options that hold, change or gather what goes out, and what the SDK says about them.
final class OptionsTests: XCTestCase {
    private enum OrderError: Error { case outOfStock }

    private func started(
        _ transport: FakeTransport, console: Console = Console(), clock: Clock? = nil, folder: URL = temporaryFolder(),
        change: (inout FitaOptions) -> Void = { _ in }
    ) -> Client {
        let client = makeClient(transport: transport, console: console, clock: clock)
        client.start(key: publicKey, options: options(folder, change))
        return client
    }

    private func messages(_ transport: FakeTransport) -> [String] {
        transport.to("/v1/logs").flatMap(\.items).compactMap { $0["message"]?.string }
    }

    func testAnIgnoredErrorDoesNotGoOut() async {
        let transport = FakeTransport()
        let client = started(transport) { o in
            o.ignoreErrors = ["outOfStock"]
            o.ignoreErrorExpressions = ["^Timeout \\d+$"]
        }
        XCTAssertNil(client.captureError(OrderError.outOfStock, nil), "without an id to show")
        XCTAssertNil(client.captureError(NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timeout 30"]), nil))
        XCTAssertNotNil(client.captureError(NSError(domain: "x", code: 1, userInfo: [NSLocalizedDescriptionKey: "another"]), nil))
        _ = await client.flush(timeout: 60)
        XCTAssertEqual(transport.to("/api/1/envelope").count, 1)
    }

    func testAnIgnoredCrashDoesNotGoOut() async {
        for (ignored, expected) in [(["NSRangeException: "], 0), ([], 1)] {
            let folder = temporaryFolder()
            let store = CrashStore(folder: folder)
            store.recordUncaught(type: "NSRangeException", value: "index 3", addresses: [0x10])
            let transport = FakeTransport()
            let client = makeClient(transport: transport)
            client.start(
                key: publicKey,
                options: options(folder) { o in
                    o.captureCrashes = true
                    o.ignoreErrors = ignored
                })
            _ = await client.close(timeout: 60)
            XCTAssertEqual(transport.to("/api/1/envelope").count, expected)
            XCTAssertNil(store.pendingId(), "and it does not come back")
        }
    }

    func testTheBurstCapSaysWhatItDropped() async {
        let transport = FakeTransport()
        let console = Console()
        let clock = Clock()
        let client = started(transport, console: console, clock: clock) { $0.burst = FitaBurst(max: 2, period: 1) }
        for i in 0..<5 { client.log(.info, "info \(i)", nil) }
        client.log(.error, "the error", nil)
        clock.advance(1)
        client.log(.info, "next", nil)
        for _ in 0..<3 { client.log(.info, "over", nil) }
        _ = await client.flush(timeout: 60)
        XCTAssertEqual(
            messages(transport).sorted(),
            [
                "fita: 2 logs dropped by the burst cap", "fita: 3 logs dropped by the burst cap", "info 0", "info 1", "next", "over",
                "the error",
            ])
        let summary = transport.to("/v1/logs").flatMap(\.items).first { $0["fita.dropped"] == .int(3) }
        XCTAssertEqual(summary?["level"], .string("warn"))
        XCTAssertEqual(summary?["service"], .string("test"))
        XCTAssertEqual(console.all.filter { $0.contains("dropped by the burst cap") }.count, 1, "\(console.all)")
        _ = await client.flush(timeout: 60)
        XCTAssertEqual(messages(transport).count, 7, "each drop is said once")
    }

    func testTheClockMovedBackDoesNotHoldTheLogs() {
        var burst = Burst(FitaBurst(max: 1, period: 5))
        let now = Date()
        XCTAssertTrue(burst.admit(now, high: false).keep)
        XCTAssertFalse(burst.admit(now, high: false).keep)
        XCTAssertTrue(burst.admit(now.addingTimeInterval(-86_400), high: false).keep)
        burst = Burst(.off)
        for _ in 0..<20_000 { XCTAssertTrue(burst.admit(now, high: false).keep) }
    }

    func testTheBatchFollowsTheOption() async {
        let transport = FakeTransport()
        let client = started(transport) { $0.batch = FitaBatch(interval: 60, maxItems: 2) }
        for i in 0..<4 { client.log(.info, "\(i)", nil) }
        client.waitIdle()
        XCTAssertTrue(eventually { transport.to("/v1/logs").count == 2 }, "two at a time, without waiting for the interval")
        XCTAssertEqual(transport.to("/v1/logs").map(\.items.count), [2, 2])
        _ = await client.close(timeout: 1)
    }

    func testTheScreenGoesInTheLogsAndTheErrors() async {
        let folder = temporaryFolder()
        let transport = FakeTransport()
        let client = started(transport, folder: folder) { $0.captureCrashes = true }
        client.log(.info, "before", nil)
        client.screen("checkout")
        client.log(.info, "after", nil)
        _ = client.captureError(OrderError.outOfStock, nil)
        client.waitIdle()
        XCTAssertEqual(
            JSONFile.read(folder.appendingPathComponent("crash/scope.json"))?["tags"]?["screen"], .string("checkout"), "for the crash")
        _ = await client.close(timeout: 60)
        let logs = transport.to("/v1/logs").flatMap(\.items)
        XCTAssertNil(logs.first { $0["message"] == .string("before") }?["screen"])
        XCTAssertEqual(logs.first { $0["message"] == .string("after") }?["screen"], .string("checkout"))
        XCTAssertEqual(transport.to("/api/1/envelope").first?.envelopeEvent?["tags"]?["screen"], .string("checkout"))
    }

    /// Sent to a lookalike, the `traceparent` would hand the trace's id to someone else.
    func testTheTraceparentGoesOnlyToTheTargets() {
        let client = started(FakeTransport()) { o in
            o.host = "https://in.shop.example"
            o.tracePropagationTargets = ["https://api.shop.example", "https://cdn.example/v2", "Orders.example", "localhost:3001"]
            o.tracePropagationExpressions = ["^https://[a-z]+\\.internal\\.example/"]
        }
        let yes = [
            "https://api.shop.example/orders", "https://api.shop.example?x=1", "https://cdn.example/v2/a", "https://orders.example/",
            "https://eu.orders.example/", "http://localhost:3001/x", "https://pay.internal.example/x", "HTTPS://API.shop.example/x",
        ]
        let no = [
            "https://api.shop.example.other.site/", "https://cdn.example/v2x", "https://fakeorders.example/", "http://localhost:3002/x",
            "https://in.shop.example/v1/logs", "https://a.b.internal.example.other/x", "https://api.shop.example:8443/",
        ]
        for url in yes { XCTAssertNotNil(client.traceparent(for: URL(string: url)!), url) }
        for url in no { XCTAssertNil(client.traceparent(for: URL(string: url)!), url) }
    }

    /// An option out of range is said, and never corrected in silence.
    func testTheOptionsOutOfRangeAreSaid() {
        let console = Console()
        let transport = FakeTransport()
        var deps = Client.Dependencies()
        deps.transport = transport
        deps.console = console.sink
        deps.environment = ["FITA_LOG_LEVEL": "shout"]
        deps.device = Device(osName: "iOS", osVersion: "", model: "x", appVersion: nil, appBuild: nil, appIdentifier: nil)
        deps.platform = false
        let client = Client(deps)
        client.start(
            key: publicKey,
            options: options(temporaryFolder()) { o in
                o.release = nil
                o.batch = FitaBatch(interval: .nan, maxItems: 500, maxBytes: 10)
                o.burst = FitaBurst(max: -1)
                o.hangThreshold = 0
                o.ignoreErrorExpressions = ["("]
                o.tracePropagationExpressions = ["["]
            })
        let expected = [
            "FITA_LOG_LEVEL \"shout\" is not a level", "burst takes a max from zero", "hangThreshold must be more than zero: using 2.0 s",
            "batch.interval goes from 0.1 to 60.0: using 1.0", "batch.maxItems goes from 1 to 100: using 100",
            "batch.maxBytes goes from 1024 to 61440: using 1024", "\"(\" in ignoreErrorExpressions", "\"[\" in tracePropagationExpressions",
            "no release",
        ]
        XCTAssertEqual(console.all.count, expected.count, "\(console.all)")
        for text in expected { XCTAssertTrue(console.all.contains { $0.contains(text) }, text) }
    }

    func testACallBeforeStartIsSaidOnce() {
        for call in [{ $0.log(.info, "x", nil) }, { _ = $0.captureError(nil, nil) }, { _ = $0.flag("a", fallback: true) }]
            as [(Client) -> Void]
        {
            let console = Console()
            let client = makeClient(console: console)
            call(client)
            client.track("purchased", nil)
            XCTAssertEqual(console.all.count, 1, "\(console.all)")
            XCTAssertTrue(console.all[0].contains("before Fita.start"))
        }
        // turned off on purpose, or with the wrong key, that was already said
        let console = Console()
        let client = makeClient(console: console)
        client.start(key: publicKey, options: options(temporaryFolder()) { $0.enabled = false })
        client.log(.info, "x", nil)
        XCTAssertEqual(console.all, [])
    }
}
