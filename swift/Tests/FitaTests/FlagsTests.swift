import Foundation
import XCTest

@testable import Fita

/// Fetching the flags without the network: it repeats by itself, with the same backoff as Android and Flutter, and
/// stops when it is no use.
final class FlagsTests: XCTestCase {
    private func started(_ transport: FakeTransport, console: Console = Console()) -> Client {
        let client = makeClient(transport: transport, console: console)
        client.start(key: publicKey, options: options(temporaryFolder()))
        return client
    }

    private func asked(_ transport: FakeTransport) -> [String] {
        transport.to("/v1/flags").compactMap { $0.json?["context"]?["id"]?.string }
    }

    func testAFailedSearchIsTriedAgain() async {
        for failure in [SendResult.retry(after: nil), .retry(after: 300), .ok(Data("<html>".utf8))] {
            let transport = FakeTransport()
            transport.flagsDelay = 0
            transport.answer("/v1/flags", failure)
            let client = started(transport)
            // at least: on a slow machine, the third one (2 s later) may go out before this one looks
            XCTAssertTrue(eventually { self.asked(transport).count >= 2 }, "\(failure): again in 1 s")
            transport.answer("/v1/flags", .ok(Data(#"{"flags":{"a":{"variant":"on","value":""}}}"#.utf8)))
            let ready = await client.ready(timeout: 60)
            XCTAssertTrue(ready, "\(failure)")
            XCTAssertTrue(client.flag("a", fallback: false))
            XCTAssertGreaterThanOrEqual(asked(transport).count, 3, "\(failure)")
            _ = await client.close(timeout: 1)
        }
    }

    func testARefusalIsNotRepeated() async {
        for (status, warning) in [(401, "rejected (401)"), (302, "redirect (302)"), (404, nil)] {
            let transport = FakeTransport()
            transport.flagsDelay = 0
            transport.answer("/v1/flags", .refused(status: status, code: "x"))
            let console = Console()
            let client = started(transport, console: console)
            let ready = await client.ready(timeout: 1.3)
            XCTAssertFalse(ready)
            XCTAssertEqual(asked(transport).count, 1, "\(status)")
            XCTAssertEqual(console.all.count, warning == nil ? 0 : 1, "\(console.all)")
            if let warning { XCTAssertTrue(console.all.first?.contains(warning) ?? false, "\(console.all)") }
            _ = await client.close(timeout: 1)
        }
    }

    func testAnotherPersonIsAskedRightAwayAndTheOldSearchStops() async {
        let transport = FakeTransport()
        transport.flagsDelay = 0
        transport.answer("/v1/flags", .retry(after: nil))
        let client = started(transport)
        XCTAssertTrue(eventually { self.asked(transport).count == 1 })
        client.identify("u_1", email: nil, company: nil)
        XCTAssertEqual(asked(transport).last, "u_1", "right away, without waiting for the rest")
        XCTAssertTrue(eventually { self.asked(transport).count >= 3 })
        XCTAssertEqual(asked(transport).dropFirst().filter { $0 != "u_1" }, [], "only the current user's is repeated")
        _ = await client.close(timeout: 1)
    }

    func testCloseStopsTheSearch() async {
        let transport = FakeTransport()
        transport.flagsDelay = 0
        transport.answer("/v1/flags", .retry(after: nil))
        let client = started(transport)
        XCTAssertTrue(eventually { self.asked(transport).count == 1 })
        _ = await client.close(timeout: 0.1)
        // on a slow machine, the second attempt (1 s) goes out before close; the next one would come in 2 s
        let before = asked(transport).count
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertEqual(asked(transport).count, before)
    }
}
