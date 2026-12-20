import Foundation
import XCTest

@testable import Fita

/// The device, the visit, the user and the flags over time.
final class VisitTests: XCTestCase {
    private func started(
        _ transport: FakeTransport = FakeTransport(), _ folder: URL, _ clock: Clock? = nil, console: Console = Console(),
        change: (inout FitaOptions) -> Void = { _ in }
    ) -> Client {
        let client = makeClient(transport: transport, console: console, clock: clock)
        client.start(key: publicKey, options: options(folder, change))
        return client
    }

    private func event(_ name: String, _ transport: FakeTransport) -> JSON? {
        transport.to("/v1/events").flatMap(\.items).first { $0["name"]?.string == name }
    }

    func testANewVisitAfterHalfAnHour() async {
        let folder = temporaryFolder()
        let clock = Clock()
        let transport = FakeTransport()
        let first = started(transport, folder, clock)
        first.track("one", nil)
        clock.advance(29 * 60)
        first.track("two", nil)
        clock.advance(31 * 60)
        first.track("three", nil)
        _ = await first.close(timeout: 60)
        let sessions = ["one", "two", "three"].map { event($0, transport)?["session_id"]?.string }
        XCTAssertNotNil(sessions[0])
        XCTAssertEqual(sessions[0], sessions[1])
        XCTAssertNotEqual(sessions[1], sessions[2])

        // the app opens again: in less than 30 min it is the same visit, and after that, another one from the same device
        clock.advance(10 * 60)
        let second = started(transport, folder, clock)
        second.track("four", nil)
        _ = await second.close(timeout: 60)
        clock.advance(40 * 60)
        let third = started(transport, folder, clock)
        third.track("five", nil)
        _ = await third.close(timeout: 60)
        XCTAssertEqual(event("four", transport)?["session_id"]?.string, sessions[2])
        XCTAssertNotEqual(event("five", transport)?["session_id"]?.string, sessions[2])
        XCTAssertEqual(event("five", transport)?["visitor_id"], event("one", transport)?["visitor_id"])
    }

    func testTheVisitIsWrittenAtMostEveryThirtySeconds() async {
        let folder = temporaryFolder()
        let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
        let client = started(FakeTransport(), folder, clock)
        func last() -> Double? {
            client.waitIdle()
            return JSONFile.read(folder.appendingPathComponent("visit.json"))?["last"]?.number
        }
        XCTAssertEqual(last(), 1_800_000_000)
        clock.advance(10)
        client.track("a", nil)
        XCTAssertEqual(last(), 1_800_000_000)
        client.backgrounded()
        XCTAssertEqual(last(), 1_800_000_010, "going to the background, right away")
        clock.advance(31)
        client.track("b", nil)
        XCTAssertEqual(last(), 1_800_000_041)
        _ = await client.close(timeout: 1)
    }

    func testTheAppOpeningAndTheBackground() async {
        let folder = temporaryFolder()
        let transport = FakeTransport()
        transport.answer("/v1/logs", .retry(after: 60))
        let client = started(transport, folder)
        client.appOpened(cold: true, startMillis: 420)
        client.appOpened(cold: false, startMillis: nil)
        _ = await client.flush(timeout: 60)
        let opened = transport.to("/v1/events").flatMap(\.items).filter { $0["name"]?.string == "app.open" }
        XCTAssertEqual(
            opened.map { $0["properties"] },
            [.object([("cold", .bool(true)), ("start_ms", .int(420))]), .object([("cold", .bool(false))])])

        client.log(.info, "before going to the background", nil)
        client.backgrounded()
        client.waitIdle()
        let saved = (try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("queue/logs").path)) ?? []
        XCTAssertEqual(saved.count, 1, "iOS can close the app there: the log is already on disk")
        _ = await client.close(timeout: 0.1)
    }

    func testConsentLateCountsTheScreenOfNow() async {
        let transport = FakeTransport()
        let client = started(transport, temporaryFolder()) { $0.consent = .pending }
        client.screen("  checkout  ")
        client.screen("   ")
        client.consent(true)
        client.consent(true)
        _ = await client.flush(timeout: 60)
        let views = transport.to("/v1/events").flatMap(\.items)
        XCTAssertEqual(views.map { $0["title"]?.string }, ["checkout"])
        XCTAssertEqual(views.first?["path"]?.string, "/checkout")
        _ = await client.close(timeout: 1)
    }

    func testCallsWithNothingToSayDoNothing() async {
        let transport = FakeTransport()
        let client = started(transport, temporaryFolder())
        client.identify("", email: "a@b.c", company: nil)
        client.track("", nil)
        client.screen("")
        _ = await client.flush(timeout: 60)
        XCTAssertTrue(transport.to("/v1/events").isEmpty)
        _ = await client.close(timeout: 1)
        client.identify("u_1", email: nil, company: nil)
        client.scope(userId: "u_1", flags: [:], screen: nil)
        client.consent(false)
        XCTAssertNil(client.captureError(NSError(domain: "x", code: 1), nil))
        XCTAssertNil(client.traceparent(for: URL(string: "https://api.shop.example")!))
        let again = await client.close(timeout: 1)
        XCTAssertTrue(again, "turning off again does nothing")
    }

    // MARK: - The flags

    func testTheAnswerOfThePreviousPersonIsThrownAway() async {
        let transport = FakeTransport()
        transport.flags = ["a": ("on", "")]
        transport.flagsDelay = 0.3
        let client = started(transport, temporaryFolder())
        client.identify("u_1", email: nil, company: nil)
        // the device's fetch, still on its way, does not count as the user's
        let early = await client.ready(timeout: 0.05)
        XCTAssertFalse(early)
        let ready = await client.ready(timeout: 60)
        XCTAssertTrue(ready)
        XCTAssertEqual(transport.to("/v1/flags").compactMap { $0.json?["context"]?["id"]?.string }.last, "u_1")
        client.waitIdle()
        _ = await client.close(timeout: 1)
    }

    func testTheValueOfAConfigurationFlag() async {
        let transport = FakeTransport()
        transport.flags = ["limit": ("b", "50"), "button": ("new", ""), "disabled": ("off", "")]
        let client = started(transport, temporaryFolder())
        _ = await client.ready(timeout: 60)
        XCTAssertEqual(client.variant("limit", fallback: "10"), "50", "with a value, it is the value")
        XCTAssertEqual(client.variant("button", fallback: "old"), "new", "without a value, the variant")
        XCTAssertFalse(client.flag("disabled", fallback: true))
        _ = await client.close(timeout: 1)
        XCTAssertEqual(client.variant("limit", fallback: "10"), "50", "after close, the last answer")
        XCTAssertEqual(client.variant("another", fallback: "10"), "10")
    }

    func testSavedFlagsAreOfOnePersonAndOneDay() async {
        let folder = temporaryFolder()
        let clock = Clock()
        let online = FakeTransport()
        online.flags = ["a": ("on", "")]
        let first = started(online, folder, clock)
        first.identify("u_1", email: nil, company: nil)
        _ = await first.ready(timeout: 60)
        _ = await first.close(timeout: 1)

        let offline = FakeTransport()
        offline.answer("/v1/flags", .retry(after: nil))
        let second = started(offline, folder, clock)
        XCTAssertFalse(second.flag("a", fallback: false), "the saved ones are u_1's, not the device's")
        second.identify("u_1", email: nil, company: nil)
        XCTAssertTrue(second.flag("a", fallback: false))
        _ = await second.close(timeout: 0.1)

        clock.advance(25 * 60 * 60)
        let third = started(offline, folder, clock)
        third.identify("u_1", email: nil, company: nil)
        XCTAssertFalse(third.flag("a", fallback: false), "yesterday's does not apply")
        _ = await third.close(timeout: 0.1)
    }

    func testRefusedFlagsWarnAndBrokenOnesDoNot() async {
        for (answer, warnings) in [
            (SendResult.refused(status: 401, code: "invalid_key"), 1), (.refused(status: 422, code: "x"), 0), (.ok(Data("{".utf8)), 0),
            (.ok(Data(#"{"flags":{"a":{"value":"no variant"},"b":7}}"#.utf8)), 0),
        ] {
            let transport = FakeTransport()
            transport.flagsDelay = 0
            transport.answer("/v1/flags", answer)
            let console = Console()
            let client = started(transport, temporaryFolder(), console: console)
            _ = await client.ready(timeout: 0.3)
            XCTAssertTrue(client.flag("a", fallback: true))
            XCTAssertEqual(console.all.filter { $0.contains("the flags were rejected") }.count, warnings, "\(answer)")
            _ = await client.close(timeout: 0.1)
        }
    }

    func testCloseReleasesWhoWaitsForTheFlags() async {
        let transport = FakeTransport()
        transport.flagsDelay = 60
        let client = started(transport, temporaryFolder())
        async let waiting = client.ready(timeout: 30)
        try? await Task.sleep(nanoseconds: 100_000_000)
        let start = Date()
        _ = await client.close(timeout: 0.1)
        let ready = await waiting
        XCTAssertFalse(ready)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }
}
