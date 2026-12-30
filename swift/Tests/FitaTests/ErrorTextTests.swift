import Foundation
import XCTest

@testable import Fita

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What the message, the details and the causes of an error say, and the user's data that stays out of them.
final class ErrorTextTests: XCTestCase {
    private enum ShopError: Error {
        case outOfStock(order: Int)
        case network(Error)
        case failed(step: String, Error?)
        case many(errors: [Error])
        case sent(status: Int, host: String)
    }

    private struct Wrapped: Error {
        let step: String
        let inner: Error
    }

    private struct PaymentError: Error {
        let code: String
        let statusCode: Int
        let customer: String
    }

    private static let address = "https://api.shop.example:8443/orders?email=ana@example.com"

    private var offline: NSError {
        NSError(
            domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet,
            userInfo: [
                NSLocalizedDescriptionKey: "The Internet connection appears to be offline.",
                NSURLErrorFailingURLErrorKey: URL(string: ErrorTextTests.address)!, "request": "Bearer abc",
            ])
    }

    private func details(_ error: Error) -> [String: JSON] {
        Dictionary(uniqueKeysWithValues: ErrorReport.allDetails(error))
    }

    func testTheTextOfASwiftErrorStaysAsSwiftWritesIt() {
        XCTAssertEqual(ErrorReport.describe(ShopError.outOfStock(order: 88231)).value, "outOfStock(order: 88231)")
        XCTAssertEqual(
            ErrorReport.describe(PaymentError(code: "51", statusCode: 402, customer: "c")).value,
            #"PaymentError(code: "51", statusCode: 402, customer: "c")"#)
    }

    /// Swift writes a Foundation error inside another with its whole `userInfo`: the address that failed, the request.
    func testAnErrorInsideAnotherGoesWithoutItsUserInfo() {
        let text = "NSURLErrorDomain -1009: The Internet connection appears to be offline."
        let network = ErrorReport.describe(ShopError.network(offline)).value
        XCTAssertEqual(network, "network(\(text))")
        XCTAssertEqual(ErrorReport.describe(ShopError.failed(step: "pay", offline)).value, "failed(step: \"pay\", \(text))")
        XCTAssertEqual(ErrorReport.describe(ShopError.failed(step: "pay", nil)).value, "failed(step: \"pay\", nil)")
        XCTAssertEqual(ErrorReport.describe(Wrapped(step: "pay", inner: offline)).value, "Wrapped(step: \"pay\", inner: \(text))")
        let url = ErrorReport.describe(URLError(.timedOut, userInfo: [NSURLErrorFailingURLErrorKey: URL(string: ErrorTextTests.address)!]))
        XCTAssertFalse(url.value.contains("ana@example.com"), url.value)
    }

    private struct Order: Decodable {
        enum Plan: String, Decodable { case pro }
        let plan: Plan
        let price: Int
    }

    /// The value that did not fit is the user's.
    func testWhatCodableCouldNotReadDoesNotSayTheValue() {
        func text(_ json: String) -> String {
            do {
                _ = try JSONDecoder().decode([Order].self, from: Data(json.utf8))
                return "read"
            } catch { return ErrorReport.describe(error).value }
        }
        let plan = text(#"[{"plan":"ana@example.com","price":1}]"#)
        XCTAssertTrue(plan.hasPrefix("dataCorrupted at 0.plan: "), plan)
        XCTAssertTrue(plan.hasSuffix("from invalid String value [redacted]"), plan)
        XCTAssertTrue(text(#"[{"plan":"pro","price":"ana@example.com"}]"#).hasPrefix("typeMismatch at 0.price: "))
        XCTAssertTrue(text(#"[{"plan":"pro"}]"#).hasPrefix("keyNotFound(price) at 0"))
        XCTAssertFalse(text("[{ana@example.com").contains("ana@example.com"))
    }

    func testTheQueryOfTheDatabaseStaysOut() {
        let error = NSError(
            domain: "GRDB.DatabaseError", code: 19,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "SQLite error 19: UNIQUE constraint failed: user.email - while executing `INSERT INTO user VALUES (?)` with arguments [\"ana@example.com\"]"
            ])
        XCTAssertEqual(ErrorReport.describe(error).value, "SQLite error 19: UNIQUE constraint failed: user.email")
    }

    func testTheDetailsAreAClosedList() {
        XCTAssertEqual(
            details(offline), ["error.code": .int(-1009), "error.hostname": .string("api.shop.example"), "error.port": .int(8443)])
        XCTAssertEqual(
            details(PaymentError(code: "51", statusCode: 402, customer: "ana")),
            ["error.code": .string("51"), "error.statusCode": .int(402)])
        XCTAssertEqual(details(ShopError.sent(status: 503, host: "x")), ["error.status": .int(503)])
        XCTAssertEqual(details(ShopError.outOfStock(order: 1)), [:], "the position of the case is not a code")
        XCTAssertEqual(details(NSError(domain: NSPOSIXErrorDomain, code: 61))["error.errno"], .int(61))
        let long = PaymentError(code: String(repeating: "x", count: 500), statusCode: 1, customer: "")
        XCTAssertEqual(details(long)["error.code"]?.string?.count, 200)
    }

    func testTheAppsFieldWinsOverTheDetail() async {
        let transport = FakeTransport()
        let client = makeClient(transport: transport)
        client.start(key: publicKey, options: options(temporaryFolder()))
        _ = client.captureError(PaymentError(code: "51", statusCode: 402, customer: "ana"), ["error.code": "mine", "order": 7])
        _ = client.captureError(nil, nil)
        _ = await client.flush(timeout: 60)
        let events = transport.to("/api/1/envelope").compactMap(\.envelopeEvent)
        let paid = events.first { $0["extra"]?["order"] != nil }
        XCTAssertEqual(paid?["extra"]?["error.code"], .string("mine"))
        XCTAssertEqual(paid?["extra"]?["error.statusCode"], .int(402))
        let nothing = events.first { $0["extra"]?["order"] == nil }?["exception"]?["values"]?.array?.last
        XCTAssertEqual(nothing?["type"], .string("Error"))
        XCTAssertEqual(nothing?["value"], .string("No error was given (nil)"))
        XCTAssertNotNil(nothing?["stacktrace"], "where it was called from")
    }

    func testAnErrorInALogGoesWithItsCausesAndDetails() async {
        let transport = FakeTransport()
        let client = makeClient(transport: transport)
        client.start(key: publicKey, options: options(temporaryFolder()))
        let cause = NSError(
            domain: "Card", code: 3, userInfo: [NSLocalizedDescriptionKey: "refused", NSUnderlyingErrorKey: offline])
        client.log(.error, "payment failed", ["error": ShopError.many(errors: [cause, offline])])
        _ = await client.flush(timeout: 60)
        let error = transport.to("/v1/logs").first?.items.first?["error"]
        XCTAssertTrue(error?["type"]?.string?.hasSuffix("ShopError") ?? false)
        XCTAssertEqual(error?["errors"]?.array?.compactMap { $0["message"]?.string }.first, "refused")
        XCTAssertNil(error?["errors"]?.array?.first?["cause"], "only the first level opens")

        client.log(.error, "again", ["error": cause])
        _ = await client.flush(timeout: 60)
        let again = transport.to("/v1/logs").last?.items.first?["error"]
        XCTAssertEqual(again?["code"], .int(3))
        XCTAssertEqual(again?["cause"]?["hostname"], .string("api.shop.example"))
        XCTAssertFalse(transport.to("/v1/logs").contains { $0.body.contains("ana@example.com") || $0.body.contains("Bearer") })
    }

    /// A group inside itself, and one with hundreds: the event ends, and stays small.
    func testAGroupWithoutEndEnds() {
        final class Endless: NSError, @unchecked Sendable {
            override var userInfo: [String: Any] {
                [ErrorReport.multipleErrorsKey: Array(repeating: self, count: 300), NSUnderlyingErrorKey: self]
            }
        }
        let endless = Endless(domain: "loop", code: 1)
        let values = ErrorReport.values(endless, addresses: [], images: [], handled: true, mechanism: "generic")
        XCTAssertLessThanOrEqual(values.count, ErrorReport.maxValues)
        XCTAssertEqual(details(endless), ["error.code": .int(1)])
        XCTAssertLessThan(JSON.from(["error": endless]).text.utf8.count, 10_000)
    }
}
