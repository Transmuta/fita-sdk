import Foundation
import XCTest

@testable import Fita

final class ClientTests: XCTestCase {
    private func started(
        _ transport: FakeTransport = FakeTransport(), console: Console = Console(), folder: URL = temporaryFolder(),
        clock: Clock? = nil, change: (inout FitaOptions) -> Void = { _ in }
    ) -> Client {
        let client = makeClient(transport: transport, console: console, clock: clock)
        client.start(key: publicKey, options: options(folder, change))
        return client
    }

    // MARK: - Turning on

    func testRefusesTheSecretKeyLoudly() async {
        let transport = FakeTransport()
        let console = Console()
        let client = makeClient(transport: transport, console: console)
        client.start(key: secretKey, options: options(temporaryFolder()))
        client.log(.info, "nothing", nil)
        XCTAssertFalse(client.flag("x", fallback: false))
        XCTAssertTrue(console.all.contains { $0.contains("SECRET") })
        _ = await client.flush(timeout: 0.2)
        XCTAssertTrue(transport.all.isEmpty)
    }

    func testDoesNotStartWithoutKeyOrWithUnsafeHost() {
        for (key, host, expected) in [
            (nil, nil, "no key"), ("fita_br_api_abc12345", nil, "public API key"),
            (publicKey, "http://collector.example", "HTTPS"),
        ] as [(String?, String?, String)] {
            let console = Console()
            let transport = FakeTransport()
            let client = makeClient(transport: transport, console: console)
            client.start(key: key, options: options(temporaryFolder()) { $0.host = host })
            client.start(key: key, options: options(temporaryFolder()) { $0.host = host })
            XCTAssertEqual(console.all.filter { $0.contains(expected) }.count, 1, "\(expected): \(console.all)")
            XCTAssertTrue(transport.all.isEmpty)
        }
    }

    func testEnvironmentWinsOverCode() {
        let transport = FakeTransport()
        var deps = Client.Dependencies()
        deps.transport = transport
        deps.console = Console().sink
        deps.platform = false
        deps.environment = ["FITA_KEY": publicKey, "FITA_HOST": "http://localhost:7", "FITA_ENV": "staging", "FITA_RELEASE": "9.9.9"]
        let client = Client(deps)
        client.start(key: "fita_br_pub_other1234567", options: options(temporaryFolder()) { $0.env = "production" })
        XCTAssertTrue(eventually { !transport.to("/v1/flags").isEmpty })
        let request = transport.to("/v1/flags")[0]
        XCTAssertTrue(request.url.hasPrefix("http://localhost:7/"))
        XCTAssertEqual(request.headers["Authorization"], "Bearer \(publicKey)")
        XCTAssertEqual(request.json?["env"]?.string, "staging")

        var off = Client.Dependencies()
        let quiet = FakeTransport()
        off.transport = quiet
        off.platform = false
        off.environment = ["FITA_ENABLED": "false"]
        let disabled = Client(off)
        disabled.start(key: publicKey, options: options(temporaryFolder()))
        disabled.log(.info, "nothing", nil)
        disabled.waitIdle()
        XCTAssertTrue(quiet.all.isEmpty)
    }

    // MARK: - The mobile scenario, end to end on the fake transport

    func testScenario() async throws {
        let transport = FakeTransport()
        transport.flags = ["new-checkout": ("on", "true")]
        let console = Console()
        let seen = Locked<[FitaItem.Kind]>([])
        let client = started(transport, console: console) { o in
            o.beforeSend = { item in
                seen.withLock { $0.append(item.kind) }
                return item
            }
        }

        XCTAssertFalse(client.flag("new-checkout", fallback: false), "before the flags, the fallback")
        let ready = await client.ready(timeout: 60)
        XCTAssertTrue(ready)
        client.identify("u_4932", email: "ana@example.com", company: "Shop X")
        let again = await client.ready(timeout: 60)
        XCTAssertTrue(again)
        XCTAssertTrue(client.flag("new-checkout", fallback: false))
        XCTAssertFalse(client.flag("internal-limit", fallback: false), "a flag that did not come stays at the fallback")
        XCTAssertTrue(client.flag("new-checkout", fallback: false))
        client.screen("checkout")
        client.track("purchased", ["revenue": 129.9, "order": 88231])
        client.log(.info, "charging order", ["order": 88231, "password": "must-not-leak", "cpf": "529.982.247-25"])
        let cause = NSError(domain: "Database", code: 1, userInfo: [NSLocalizedDescriptionKey: "database timeout"])
        let error = NSError(domain: "Gateway", code: 2, userInfo: [NSLocalizedDescriptionKey: "gateway down", NSUnderlyingErrorKey: cause])
        let id = client.captureError(error, ["order": 88231])
        XCTAssertEqual(id?.count, 32)
        let closed = await client.close(timeout: 60)
        XCTAssertTrue(closed)

        // the flags: the first fetch with the device, the second with the user, always with device: app
        let flagRequests = transport.to("/v1/flags").compactMap(\.json)
        XCTAssertEqual(flagRequests.count, 2)
        XCTAssertEqual(flagRequests.last?["context"]?["id"]?.string, "u_4932")
        XCTAssertEqual(flagRequests.last?["context"]?["email"]?.string, "ana@example.com")
        XCTAssertEqual(flagRequests.last?["context"]?["device"]?.string, "app")

        // the events
        let events = transport.to("/v1/events").flatMap(\.items)
        let types = events.compactMap { $0["type"]?.string }
        XCTAssertEqual(types.filter { $0 == "exposure" }.count, 1, "the exposure goes out once per flag and user")
        XCTAssertTrue(types.contains("identify"))
        XCTAssertTrue(types.contains("pageview"))
        let identify = events.first { $0["type"]?.string == "identify" }
        XCTAssertEqual(identify?["traits"]?["company"]?.string, "Shop X")
        XCTAssertEqual(identify?["person_id"]?.string, "u_4932")
        let view = events.first { $0["type"]?.string == "pageview" }
        XCTAssertEqual(view?["path"]?.string, "/checkout")
        let bought = events.first { $0["name"]?.string == "purchased" }
        XCTAssertEqual(bought?["properties"]?["revenue"], .double(129.9))
        XCTAssertEqual(bought?["path"]?.string, "/checkout")
        for event in events {
            XCTAssertEqual(event["device"]?.string, "app")
            XCTAssertEqual(event["visitor_id"]?.string?.count, 22)
            XCTAssertNotNil(event["session_id"]?.string)
            XCTAssertEqual(event["env"]?.string, "production")
        }
        let exposure = events.first { $0["type"]?.string == "exposure" }
        XCTAssertEqual(exposure?["flag"]?.string, "new-checkout")
        XCTAssertEqual(exposure?["variant"]?.string, "on")

        // the log, redacted, with the user and the variant
        let logRequests = transport.to("/v1/logs")
        XCTAssertEqual(logRequests.first?.headers["Content-Type"], "application/json")
        XCTAssertEqual(logRequests.first?.headers["User-Agent"], "fita-sh-ios/\(Client.version)")
        let log = logRequests.flatMap(\.items).first { $0["message"]?.string == "charging order" }
        XCTAssertEqual(log?["user_id"]?.string, "u_4932")
        XCTAssertEqual(log?["flag.new-checkout"]?.string, "on")
        XCTAssertEqual(log?["password"]?.string, "[redacted]")
        XCTAssertEqual(log?["cpf"]?.string, "[redacted]")
        XCTAssertEqual(log?["order"], .int(88231))
        XCTAssertEqual(log?["service"]?.string, "test")
        XCTAssertEqual(log?["release"]?.string, "1.0.0")
        XCTAssertEqual(log?["level"]?.string, "info")
        for request in transport.all {
            XCTAssertFalse(request.body.contains("must-not-leak"))
            XCTAssertFalse(request.body.contains("529.982.247-25"))
        }

        // the error, in Sentry's envelope, with the cause before it
        let envelopes = transport.to("/api/1/envelope")
        XCTAssertEqual(envelopes.count, 1)
        XCTAssertEqual(
            envelopes.first?.headers["X-Sentry-Auth"],
            "Sentry sentry_version=7, sentry_key=\(publicKey), sentry_client=fita-sh-ios/\(Client.version)"
        )
        XCTAssertNil(envelopes.first?.headers["Authorization"])
        let event = try XCTUnwrap(envelopes.first?.envelopeEvent)
        XCTAssertEqual(event["event_id"]?.string, id)
        XCTAssertEqual(event["platform"]?.string, "cocoa")
        XCTAssertEqual(event["user"]?["id"]?.string, "u_4932")
        XCTAssertEqual(event["tags"]?["flag.new-checkout"]?.string, "on")
        XCTAssertEqual(event["extra"]?["order"], .int(88231))
        let values = event["exception"]?["values"]?.array ?? []
        XCTAssertEqual(values.compactMap { $0["value"]?.string }, ["database timeout", "gateway down"])
        XCTAssertEqual(values.last?["mechanism"]?["handled"], .bool(true))
        XCTAssertEqual(values.last?["type"]?.string, "Gateway 2")
        XCTAssertFalse(values.last?["stacktrace"]?["frames"]?.array?.isEmpty ?? true, "the stack goes with the addresses")

        // after close, nothing
        transport.reset()
        seen.withLock { $0 = [] }
        client.log(.error, "after", nil)
        client.track("after", nil)
        // except the flag, which decides with the last answer (as in the other SDKs), without sending the exposure
        XCTAssertTrue(client.flag("new-checkout", fallback: false))
        XCTAssertFalse(client.flag("internal-limit", fallback: false))
        XCTAssertTrue(transport.all.isEmpty)
        XCTAssertEqual(seen.withLock { $0 }, [], "not even to beforeSend")
        XCTAssertTrue(console.all.isEmpty, "the SDK wrote nothing to the console: \(console.all)")
    }

    // MARK: - Consent

    func testPendingConsentHoldsAnalyticsButNotLogs() async {
        let transport = FakeTransport()
        transport.flags = ["new-checkout": ("on", "true")]
        let folder = temporaryFolder()
        let client = started(transport, folder: folder) { $0.consent = .pending }
        _ = await client.ready(timeout: 60)
        client.identify("u_1", email: nil, company: nil)
        _ = await client.ready(timeout: 60)
        XCTAssertTrue(client.flag("new-checkout", fallback: false))
        client.track("purchased", nil)
        client.log(.warn, "warning", nil)
        _ = await client.flush(timeout: 60)
        XCTAssertTrue(transport.to("/v1/events").isEmpty, "nothing from Analytics with consent pending")
        XCTAssertEqual(transport.to("/v1/logs").count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("visit.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("flags.json").path))

        client.consent(true)
        client.track("purchased", nil)
        _ = await client.flush(timeout: 60)
        XCTAssertEqual(transport.to("/v1/events").flatMap(\.items).filter { $0["name"]?.string == "purchased" }.count, 1)
        client.waitIdle()
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("visit.json").path))

        client.consent(false)
        client.waitIdle()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("visit.json").path))
        _ = await client.close(timeout: 1)
    }

    func testVisitorSurvivesRelaunchAndFlagsAreCached() async {
        let folder = temporaryFolder()
        let transport = FakeTransport()
        transport.flags = ["a": ("on", "true")]
        let first = started(transport, folder: folder)
        _ = await first.ready(timeout: 60)
        let visitor = first.currentVisitor
        _ = await first.close(timeout: 2)

        // Fita unreachable: the flags come from the last saved answer
        let offline = FakeTransport()
        offline.answer("/v1/flags", .retry(after: nil))
        let second = started(offline, folder: folder)
        XCTAssertEqual(second.currentVisitor, visitor)
        XCTAssertTrue(second.flag("a", fallback: false))
        let ready = await second.ready(timeout: 0.1)
        XCTAssertTrue(ready)
        _ = await second.close(timeout: 0.2)
    }

    /// Whoever waited for the flags and turned the SDK off right away finds them on the next launch. With many flags,
    /// because what can go wrong is the write entering the disk's queue only after it is ready.
    func testCloseRightAfterTheFlagsKeepsThem() async {
        for _ in 0..<5 {
            let folder = temporaryFolder()
            let transport = FakeTransport()
            for i in 0..<3000 { transport.flags["flag-\(i)"] = ("on", "true") }
            let client = started(transport, folder: folder)
            let ready = await client.ready(timeout: 60)
            XCTAssertTrue(ready)
            _ = await client.close(timeout: 60)
            let saved = FileManager.default.fileExists(atPath: folder.appendingPathComponent("flags.json").path)
            XCTAssertTrue(saved, "the flags were not saved")
        }
    }

    func testReadyIsFalseWhenFlagsDoNotArrive() async {
        let transport = FakeTransport()
        transport.answer("/v1/flags", .retry(after: nil))
        let client = started(transport)
        let ready = await client.ready(timeout: 0.2)
        XCTAssertFalse(ready)
        XCTAssertEqual(client.variant("x", fallback: "old"), "old")
        _ = await client.close(timeout: 0.2)
    }

    // MARK: - Sending

    func testBeforeSendRunsBeforeTheCleaning() async {
        let transport = FakeTransport()
        let client = started(transport) { o in
            o.beforeSend = { item in
                if item.kind == .log, item.data["message"] as? String == "out" { return nil }
                var changed = item
                changed.data["token"] = "secret"
                changed.data["extra"] = "added by the app"
                return changed
            }
        }
        client.log(.info, "stays", nil)
        client.log(.info, "out", nil)
        _ = await client.flush(timeout: 60)
        let logs = transport.to("/v1/logs").flatMap(\.items)
        XCTAssertEqual(logs.count, 1)
        XCTAssertEqual(logs.first?["token"]?.string, "[redacted]")
        XCTAssertEqual(logs.first?["extra"]?.string, "added by the app")
        _ = await client.close(timeout: 1)
    }

    func testLogLevelAndDevelopment() async {
        let transport = FakeTransport()
        let client = started(transport)
        client.log(.debug, "does not go out in production", nil)
        client.log(.info, "goes", nil)
        _ = await client.flush(timeout: 60)
        XCTAssertEqual(transport.to("/v1/logs").flatMap(\.items).compactMap { $0["message"]?.string }, ["goes"])
        _ = await client.close(timeout: 1)

        let console = Console()
        let quiet = FakeTransport()
        let dev = started(quiet, console: console) { $0.env = "development" }
        dev.log(.debug, "only on the console", ["senha": "x"])
        _ = await dev.flush(timeout: 1)
        XCTAssertTrue(quiet.to("/v1/logs").isEmpty)
        XCTAssertTrue(console.all.contains { $0.contains("only on the console") && $0.contains("[redacted]") })
        _ = await dev.close(timeout: 1)
    }

    func testRefusalIsDroppedWithOneWarning() async {
        let transport = FakeTransport()
        transport.answer("/v1/logs", .refused(status: 403, code: "product_not_in_plan"))
        let console = Console()
        let client = started(transport, console: console)
        client.log(.info, "one", nil)
        let flushed = await client.flush(timeout: 60)
        XCTAssertTrue(flushed, "a rejection leaves the queue")
        client.log(.info, "two", nil)
        _ = await client.flush(timeout: 60)
        XCTAssertEqual(transport.to("/v1/logs").count, 2, "each batch tried once, without repeating")
        XCTAssertEqual(console.all.filter { $0.contains("logs") }.count, 1, "\(console.all)")
        _ = await client.close(timeout: 1)
    }

    func testOfflineQueueIsSentOnTheNextLaunch() async {
        let folder = temporaryFolder()
        let offline = FakeTransport()
        offline.answer("/v1/logs", .retry(after: nil))
        offline.answer("/api/1/envelope", .retry(after: nil))
        let first = started(offline, folder: folder)
        first.log(.error, "no internet", nil)
        _ = first.captureError(NSError(domain: "X", code: 1), nil)
        let flushed = await first.close(timeout: 0.5)
        XCTAssertFalse(flushed, "without internet, the queue does not empty")

        let online = FakeTransport()
        let second = started(online, folder: folder)
        let sent = await second.flush(timeout: 60)
        XCTAssertTrue(sent)
        XCTAssertTrue(online.to("/v1/logs").flatMap(\.items).contains { $0["message"]?.string == "no internet" })
        XCTAssertEqual(online.to("/api/1/envelope").count, 1)
        _ = await second.close(timeout: 1)
    }

    // MARK: - The crash

    func testCrashFromThePreviousLaunchIsSentOnStart() async throws {
        let folder = temporaryFolder()
        let transport = FakeTransport()
        transport.flags = ["new-checkout": ("on", "true")]
        let first = started(transport, folder: folder) { $0.captureCrashes = true }
        _ = await first.ready(timeout: 60)
        first.identify("u_4932", email: nil, company: nil)
        _ = await first.ready(timeout: 60)
        _ = first.flag("new-checkout", fallback: false)
        first.waitIdle()
        first.recordUncaught(type: "NSInvalidArgumentException", value: "unhandled crash", addresses: [0x1000, 0x2000])
        // the app would die here; the next one opens on the same folder, with another version

        let next = FakeTransport()
        let second = started(next, folder: folder) { o in
            o.release = "2.0.0"
            o.captureCrashes = true
        }
        _ = await second.flush(timeout: 60)
        let event = try XCTUnwrap(next.to("/api/1/envelope").first?.envelopeEvent)
        let value = event["exception"]?["values"]?.array?.last
        XCTAssertEqual(value?["type"]?.string, "NSInvalidArgumentException")
        XCTAssertEqual(value?["value"]?.string, "unhandled crash")
        XCTAssertEqual(value?["mechanism"]?["handled"], .bool(false))
        XCTAssertEqual(value?["stacktrace"]?["frames"]?.array?.last?["instruction_addr"]?.string, "0x1000")
        XCTAssertEqual(event["level"]?.string, "fatal")
        XCTAssertEqual(event["release"]?.string, "1.0.0", "the version from when it crashed")
        XCTAssertEqual(event["user"]?["id"]?.string, "u_4932")
        XCTAssertEqual(event["tags"]?["flag.new-checkout"]?.string, "on")
        _ = await second.close(timeout: 1)
        _ = await first.close(timeout: 0.2)

        // and only once
        let third = FakeTransport()
        let reopened = started(third, folder: folder) { $0.captureCrashes = true }
        _ = await reopened.flush(timeout: 1)
        XCTAssertTrue(third.to("/api/1/envelope").isEmpty)
        _ = await reopened.close(timeout: 0.2)
    }

    // MARK: - The FitaBridge mode (Flutter, React Native)

    func testBridgeModeSendsOnlyErrorsWithTheScopeFromOutside() async {
        let transport = FakeTransport()
        transport.flags = ["new-checkout": ("on", "")]
        let client = started(transport) { $0.hybrid = true }
        client.appOpened(cold: true, startMillis: 100)
        client.track("purchased", nil)
        client.consent(true)
        client.track("purchased", nil)
        XCTAssertFalse(client.flag("new-checkout", fallback: false), "the flags belong to the outer SDK")
        client.scope(userId: "u_4932", flags: ["new-checkout": "on"], screen: "/checkout")
        _ = client.captureError(NSError(domain: "shop", code: 1), nil)
        _ = await client.flush(timeout: 2)
        XCTAssertTrue(transport.to("/v1/flags").isEmpty, "does not fetch flags")
        XCTAssertTrue(transport.to("/v1/events").isEmpty, "does not send events")
        let event = transport.to("/api/1/envelope").first?.envelopeEvent
        XCTAssertEqual(event?["user"]?["id"]?.string, "u_4932")
        XCTAssertEqual(event?["tags"]?["flag.new-checkout"]?.string, "on")
        _ = await client.close(timeout: 1)
    }

    // MARK: - The screen's name

    func testScreenNameFromAClassIsTheSameAsAndroid() {
        XCTAssertEqual(Client.screenName(fromClass: "CheckoutViewController"), "checkout")
        XCTAssertEqual(Client.screenName(fromClass: "CheckoutController"), "checkout")
        XCTAssertEqual(Client.screenName(fromClass: "OrderDetailViewController"), "order-detail")
        XCTAssertEqual(Client.screenName(fromClass: "PIXPaymentViewController"), "pix-payment")
        XCTAssertEqual(Client.screenName(fromClass: "Checkout2ViewController"), "checkout2")
        XCTAssertEqual(Client.screenName(fromClass: "ListViewController<Product>"), "list")
        XCTAssertEqual(Client.screenName(fromClass: "Shop.CheckoutViewController"), "checkout")
        XCTAssertEqual(Client.screenName(fromClass: "ViewController"), "view")
        XCTAssertEqual(Screen.path(Client.screenName(fromClass: "CheckoutViewController")), "/checkout")
        // the route the app named stays as it wrote it
        XCTAssertEqual(Screen.path("Checkout"), "/Checkout")
    }
}
