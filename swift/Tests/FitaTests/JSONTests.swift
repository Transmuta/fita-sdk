import Foundation
import XCTest

@testable import Fita

final class JSONTests: XCTestCase {
    func testWritesLikeJavaScript() {
        // the accent has to go out as it is, in UTF-8, without an escape
        let value = JSON.object([
            ("text", .string("ação \"quotes\" / slash\n\u{01}")),
            ("integer", .int(88231)),
            ("decimal", .double(129.9)),
            ("round", .double(30)),
            ("list", .array([.bool(true), .null])),
        ])
        XCTAssertEqual(
            value.text, #"{"text":"ação \"quotes\" / slash\n\u0001","integer":88231,"decimal":129.9,"round":30,"list":[true,null]}"#)
    }

    func testReadsAndKeepsTheOrder() throws {
        let text = #"{"z":1,"a":[1,2.5,"xç😀"],"m":{"k":false,"n":null},"e":1e3}"#
        let value = try XCTUnwrap(JSON.parse(text))
        XCTAssertEqual(value.members?.map(\.0), ["z", "a", "m", "e"])
        XCTAssertEqual(value["a"]?.array?[2].string, "xç😀")
        XCTAssertEqual(value["e"]?.number, 1000)
        XCTAssertNil(JSON.parse("{\"a\":1,}"))
        XCTAssertNil(JSON.parse("[1] x"))
        XCTAssertNil(JSON.parse(String(repeating: "[", count: 5000)))
    }

    func testReadsEveryEscape() {
        XCTAssertEqual(JSON.parse(#""\"\\\/\b\f\n\r\t\u00e7\ud83d\uDE00""#)?.string, "\"\\/\u{08}\u{0C}\n\r\tç😀")
        XCTAssertEqual(JSON.parse(#""\ud83d""#)?.string, "\u{FFFD}", "half a character")
        let text = "\u{08}\u{0C}\r\t\u{1F}ç😀"
        XCTAssertEqual(JSON.parse(JSON.string(text).text)?.string, text)
    }

    /// The answer from the network and the files on the device can come cut at any point.
    func testWhatIsNotJSONIsNil() {
        let broken = [
            "", " ", "{", "[", "[1", "[1 2]", "{\"a\"", "{\"a\":", "{\"a\":1", "{\"a\" 1}", "{\"a\":1 \"b\":2}", "{a:1}", "tru", "nule",
            "-", "1e999",
            "\"", "\"\\", "\"\\x\"", "\"\\u12\"", "\"\\u12zz\"", "\"\\ud83d\\u0041\"", "\"\n\"",
        ]
        for text in broken { XCTAssertNil(JSON.parse(text), text) }
        let whole = #"{"a":[1,-2.5e3,"x\u00e7"],"b":{"c":null}}"#
        XCTAssertNotNil(JSON.parse(whole))
        for cut in 1..<whole.utf8.count { XCTAssertNil(JSON.parse(Array(whole.utf8.prefix(cut))), "\(cut)") }
        XCTAssertEqual(JSON.parse(" [ ] "), .array([]))
        XCTAssertEqual(JSON.parse("{ }"), .object([]))
        XCTAssertEqual(JSON.parse("99999999999999999999"), .double(1e20), "bigger than the integer")
    }

    func testReadingAFieldOfAnotherKindIsNil() {
        let text = JSON.string("a")
        XCTAssertNil(text["a"])
        XCTAssertNil(text.array)
        XCTAssertNil(text.members)
        XCTAssertNil(text.number)
        XCTAssertNil(text.bool)
        XCTAssertNil(JSON.null.string)
        XCTAssertEqual(text.setting("a", .null), text)
        XCTAssertNotEqual(text, .null)
        XCTAssertEqual(JSON.int(2), .double(2))
        XCTAssertNotEqual(JSON.object([("a", .int(1))]), .object([("a", .int(1)), ("b", .int(2))]))
        XCTAssertNotEqual(JSON.object([("a", .int(1))]), .object([("b", .int(1))]))
    }

    private struct Order {
        let number: Int
        let senha: String
        let items: [String]
        let coupon: String?
    }

    private enum OrderError: Error {
        case outOfStock
    }

    func testFromSwiftValues() {
        let fields: [String: Any] = [
            "paid": true, "number": 88231, "amount": 129.9, "maybe": Optional<Int>.none as Any,
            "when": Date(timeIntervalSince1970: 0), "order": Order(number: 7, senha: "x", items: ["a"], coupon: nil),
            "error": OrderError.outOfStock, "set": Set([1]), "text": "hi" as Substring,
        ]
        let value = JSON.from(fields)
        XCTAssertEqual(value["paid"], .bool(true))
        XCTAssertEqual(value["number"], .int(88231))
        XCTAssertEqual(value["amount"], .double(129.9))
        XCTAssertEqual(value["maybe"], .null)
        XCTAssertEqual(value["when"]?.string, "1970-01-01T00:00:00.000Z")
        XCTAssertEqual(value["order"]?["number"], .int(7))
        XCTAssertEqual(value["order"]?["coupon"], .null)
        XCTAssertEqual(value["set"], .array([.int(1)]))
        XCTAssertEqual(value["text"]?.string, "hi")
        XCTAssertEqual(value["error"]?["message"]?.string, "outOfStock")
        // the struct becomes an object by the names, and redaction hides the password in there
        XCTAssertEqual(Redact().clean(value)["order"]?["senha"]?.string, "[redacted]")
    }

    func testEveryNumberAndTextType() {
        let id = UUID()
        let values: [(Any, JSON)] = [
            (Int8(-8), .int(-8)), (Int16(16), .int(16)), (Int32(32), .int(32)), (Int64(64), .int(64)), (UInt(1), .int(1)),
            (UInt.max, .double(Double(UInt.max))), (UInt8(8), .int(8)), (UInt16(16), .int(16)), (UInt32(32), .int(32)),
            (UInt64(64), .int(64)), (Float(0.5), .double(0.5)), (Decimal(string: "12.75")!, .double(12.75)),
            (NSNumber(value: 7), .int(7)), (NSNumber(value: 7.5), .double(7.5)), (Character("x"), .string("x")),
            (URL(string: "https://shop.example/a")!, .string("https://shop.example/a")), (id, .string(id.uuidString)),
            (Data([1, 2, 3]), .string("[3 bytes]")), (NSNull(), .null), (Optional<Any>.some(Optional<Int>.some(3) as Any) as Any, .int(3)),
            ([1: "one", 2: "two"], .object([("1", .string("one")), ("2", .string("two"))])), ((1, "a"), .array([.int(1), .string("a")])),
        ]
        for (value, expected) in values { XCTAssertEqual(JSON.from(value), expected, "\(type(of: value))") }
    }

    /// `beforeSend` receives Swift values, and what it returns becomes the same JSON.
    func testBeforeSendSeesPlainSwiftValues() {
        let json = JSON.object([
            ("a", .array([.int(1), .double(1.5), .bool(true), .null])), ("b", .object([("c", .string("x"))])),
        ])
        let any = json.toAny() as? [String: Any]
        XCTAssertEqual((any?["a"] as? [Any])?.first as? Int, 1)
        XCTAssertEqual((any?["b"] as? [String: Any])?["c"] as? String, "x")
        XCTAssertEqual(JSON.from(any), json)
    }

    func testDeepValuesAreCut() {
        var value: Any = "deep"
        for _ in 0..<40 { value = ["n": value] }
        let json = Redact().clean(JSON.from(value))
        XCTAssertTrue(json.text.contains("[…]"))
        XCTAssertFalse(json.text.contains("deep"))
    }

    func testIsoDate() {
        XCTAssertEqual(isoDate(Date(timeIntervalSince1970: 1_765_850_000.123)), "2025-12-16T01:53:20.123Z")
    }
}

final class HangTests: XCTestCase {
    private final class Reports: @unchecked Sendable {
        let lock = NSLock()
        var durations: [TimeInterval] = []
    }

    func testReportsOnceWhenTheTargetStops() {
        let target = DispatchQueue(label: "fake-main")
        let reports = Reports()
        // the target stays stopped until the watchdog notices: how long that takes depends on the machine
        let noticed = DispatchSemaphore(value: 0)
        let readStack: @Sendable () -> [UInt] = {
            noticed.signal()
            return [1, 2, 3]
        }
        let watchdog = HangWatchdog(threshold: 0.2, interval: 0.05, target: target, readStack: readStack, ignore: { false }) {
            duration, stack in
            XCTAssertEqual(stack, [1, 2, 3])
            reports.lock.lock()
            reports.durations.append(duration)
            reports.lock.unlock()
        }
        watchdog.start()
        Thread.sleep(forTimeInterval: 0.3)
        target.sync {
            XCTAssertEqual(noticed.wait(timeout: .now() + 60), .success)
            // and a while longer: it still counts once
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertTrue(
            eventually {
                reports.lock.lock()
                defer { reports.lock.unlock() }
                return reports.durations.count == 1
            })
        Thread.sleep(forTimeInterval: 0.3)
        watchdog.stop()
        reports.lock.lock()
        XCTAssertEqual(reports.durations.count, 1, "a hang counts once")
        XCTAssertGreaterThanOrEqual(reports.durations.first ?? 0, 0.2)
        reports.lock.unlock()
    }

    func testIgnoresWhileDebugging() {
        let target = DispatchQueue(label: "fake-main")
        let reports = Reports()
        let watchdog = HangWatchdog(threshold: 0.1, interval: 0.05, target: target, readStack: { [] }, ignore: { true }) { duration, _ in
            reports.lock.lock()
            reports.durations.append(duration)
            reports.lock.unlock()
        }
        watchdog.start()
        target.sync { Thread.sleep(forTimeInterval: 0.4) }
        Thread.sleep(forTimeInterval: 0.2)
        watchdog.stop()
        reports.lock.lock()
        XCTAssertTrue(reports.durations.isEmpty)
        reports.lock.unlock()
    }

    func testHangBecomesAnError() async throws {
        let transport = FakeTransport()
        let client = makeClient(transport: transport)
        client.start(key: publicKey, options: options(temporaryFolder()))
        client.captureHang(duration: 2.5, stack: [0x10, 0x20])
        _ = await client.flush(timeout: 60)
        let event = try XCTUnwrap(transport.to("/api/1/envelope").first?.envelopeEvent)
        let value = event["exception"]?["values"]?.array?.last
        XCTAssertEqual(value?["type"]?.string, "AppHang")
        XCTAssertEqual(value?["mechanism"]?["type"]?.string, "app_hang")
        XCTAssertEqual(event["extra"]?["duration_ms"], .int(2500))
        _ = await client.close(timeout: 1)
    }
}
