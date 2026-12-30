import Foundation
import XCTest

@testable import Fita

/// The worst that the app (or a corrupted file on the device) can hand over: none of this takes down or hangs the
/// app, and the rest of what is sent arrives.
final class HostileTests: XCTestCase {
    private func started(_ transport: FakeTransport, folder: URL = temporaryFolder(), change: (inout FitaOptions) -> Void = { _ in })
        -> Client
    {
        let client = makeClient(transport: transport)
        client.start(key: publicKey, options: options(folder, change))
        return client
    }

    // MARK: - The app's values

    private final class Person {
        let name: String
        let senha = "must-not-leak"
        var friends: [Person] = []

        init(_ name: String) { self.name = name }
    }

    func testAnObjectInsideItselfIsCut() {
        let ana = Person("ana")
        let bia = Person("bia")
        ana.friends = [bia, bia]
        bia.friends = [ana]
        let json = Redact().clean(JSON.from(["person": ana]))
        let friends = json["person"]?["friends"]?.array
        XCTAssertEqual(json["person"]?["name"]?.string, "ana")
        XCTAssertEqual(friends?.count, 2, "the same object twice in the list is not a cycle")
        XCTAssertEqual(friends?.last?["name"]?.string, "bia")
        XCTAssertEqual(friends?.last?["friends"], .array([.string("[circular]")]))
        XCTAssertFalse(json.text.contains("must-not-leak"))
    }

    /// Twelve people who all know each other: that is 12! paths, and the depth cap alone does not cut them.
    func testADenseGraphDoesNotFreezeTheApp() {
        let people = (0..<12).map { Person("p\($0)") }
        for one in people { one.friends = people }
        let start = Date()
        let json = JSON.from(people[0])
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        XCTAssertEqual(json["name"]?.string, "p0")
        XCTAssertTrue(json.text.contains("[…]"))
    }

    private struct EndlessMirror: CustomReflectable {
        let style: Mirror.DisplayStyle
        let label: String?

        var customMirror: Mirror {
            let label = label
            let endless = sequence(first: 0) { $0 + 1 }.lazy.map { (label: label, value: $0 as Any) }
            return Mirror(self, children: AnyCollection(Endless(endless)), displayStyle: style)
        }
    }

    /// A collection that says how many items it has, and has too many items for anyone to read them all.
    private struct Endless<Base: Sequence>: RandomAccessCollection where Base.Element == Mirror.Child {
        let base: Base

        init(_ base: Base) { self.base = base }

        var startIndex: Int { 0 }
        var endIndex: Int { .max }
        subscript(index: Int) -> Mirror.Child { base.first { _ in true } ?? (nil, index) }
    }

    func testAListWithoutEndIsCut() {
        for style in [Mirror.DisplayStyle.collection, .set, .tuple] {
            XCTAssertEqual(JSON.from(EndlessMirror(style: style, label: nil)).array?.count, Redact.maxItems * 2, "\(style)")
        }
        XCTAssertEqual(JSON.from(EndlessMirror(style: .struct, label: "field")).members?.count, Redact.maxKeys * 2)
        XCTAssertEqual(JSON.from(EndlessMirror(style: .struct, label: nil)), .object([]), "without a name, the field is left out")
    }

    func testDatesThatDoNotExistBecomeNull() {
        for seconds in [Double.infinity, -.infinity, .nan, 1e300, 8.64e12 + 1] {
            XCTAssertEqual(JSON.from(Date(timeIntervalSince1970: seconds)), .null, "\(seconds)")
        }
        XCTAssertEqual(JSON.from(Date(timeIntervalSince1970: -0.25)).string, "1969-12-31T23:59:59.750Z")
        XCTAssertEqual(JSON.from(Date(timeIntervalSince1970: -62_135_596_800)).string, "0001-01-01T00:00:00.000Z")
        XCTAssertNotNil(JSON.from(Date.distantFuture).string)
    }

    func testNumbersOutOfRange() {
        let fields: [String: Any] = [
            "nan": Double.nan, "infinite": Float.infinity, "huge": 1e300, "largest": UInt64.max, "ns": NSNumber(value: UInt64.max),
            "smallest": Int64.min,
        ]
        let json = Redact().clean(JSON.from(fields))
        XCTAssertEqual(json["nan"]?.string, "NaN")
        XCTAssertEqual(json["infinite"]?.string, "Infinity")
        XCTAssertEqual(json["huge"], .double(1e300))
        XCTAssertEqual(json["largest"], .double(Double(UInt64.max)))
        XCTAssertEqual(json["ns"], .double(Double(UInt64.max)), "does not wrap around to negative")
        XCTAssertEqual(json["smallest"], .int(.min))
        XCTAssertNotNil(JSON.parse(json.text))
    }

    /// An object whose `description` calls Fita back, or waits for a thread that calls it.
    private final class Chatty: CustomStringConvertible, CustomReflectable {
        let call: () -> Void

        init(_ call: @escaping () -> Void) { self.call = call }

        var description: String {
            call()
            return "chatty"
        }

        var customMirror: Mirror { Mirror(self, children: [(label: String?, value: Any)](), displayStyle: .enum) }
    }

    func testAnObjectThatCallsFitaWhileBeingReadDoesNotDeadlock() async {
        let transport = FakeTransport()
        let client = started(transport) { $0.tracePropagationTargets = ["api.shop.example"] }
        let talker = Chatty {
            _ = client.traceparent(for: URL(string: "https://api.shop.example/")!)
            let other = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                client.log(.info, "from another thread", nil)
                other.signal()
            }
            other.wait()
        }
        let done = expectation(description: "the calls return")
        let box = Locked<Chatty>(talker)
        Thread.detachNewThread {
            let talker = box.withLock { $0 }
            client.log(.info, "with the object", ["object": talker])
            _ = client.captureError(NSError(domain: "shop", code: 1), ["object": talker])
            client.track("purchased", ["object": talker])
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
        let sent = await client.flush(timeout: 60)
        XCTAssertTrue(sent)
        let logs = transport.to("/v1/logs").flatMap(\.items)
        XCTAssertEqual(logs.first { $0["message"]?.string == "with the object" }?["object"]?.string, "chatty")
        XCTAssertEqual(transport.to("/api/1/envelope").first?.envelopeEvent?["extra"]?["object"]?.string, "chatty")
        _ = await client.close(timeout: 1)
    }

    // MARK: - The options and the timeouts

    func testAnyTimeoutIsSafe() async {
        let transport = FakeTransport()
        transport.flags = ["a": ("on", "")]
        for timeout in [Double.infinity, 1e300, 1e12] {
            let client = started(transport)
            client.log(.info, "goes", nil)
            let ready = await client.ready(timeout: timeout)
            XCTAssertTrue(ready, "\(timeout): waits for it to arrive, and does not give up right away")
            let flushed = await client.flush(timeout: timeout)
            XCTAssertTrue(flushed, "\(timeout)")
            let closed = await client.close(timeout: timeout)
            XCTAssertTrue(closed, "\(timeout)")
        }
        let offline = FakeTransport()
        offline.answer("/v1/logs", .retry(after: nil))
        offline.answer("/v1/flags", .retry(after: nil))
        for timeout in [Double.nan, -1, -Double.infinity] {
            let client = started(offline)
            client.log(.info, "stays", nil)
            let ready = await client.ready(timeout: timeout)
            XCTAssertFalse(ready, "\(timeout)")
            let closed = await client.close(timeout: timeout)
            XCTAssertFalse(closed, "\(timeout)")
        }
    }

    /// An address that `URLComponents` reads and `URL` does not, once built.
    func testAHostThatDoesNotMakeAnAddressIsRefused() {
        for host in ["https://a%20b.example", "https://a%22b", "https://a%3Cb%3E/x", "https://a%5Cb", "https://a%25", "https://%5B"] {
            if let safe = Key.safeHost(host) {
                XCTAssertNotNil(URL(string: safe + "/v1/logs"), "\(host) -> \(safe)")
            }
            let client = started(FakeTransport()) { $0.host = host }
            client.log(.info, "x", nil)
            client.waitIdle()
        }
    }

    func testAHangThresholdThatMakesNoSenseIsTheDefault() {
        for threshold in [0, -1, Double.nan] {
            let reports = Locked(0)
            let target = DispatchQueue(label: "fake-main")
            let dog = HangWatchdog(threshold: threshold, interval: 0.02, target: target, readStack: { [] }, ignore: { false }) { _, _ in
                reports.withLock { $0 += 1 }
            }
            dog.start()
            target.sync { Thread.sleep(forTimeInterval: 0.2) }
            Thread.sleep(forTimeInterval: 0.1)
            dog.stop()
            XCTAssertEqual(reports.withLock { $0 }, 0, "\(threshold): 0.2 s is not an app hang")
        }
    }

    // MARK: - The corrupted files

    func testBrokenFilesDoNotStopTheStart() async {
        for text in [
            "", "{", "[]", "null", #"{"visitor":7,"session":"x","last":"y","flags":3,"key":null}"#, #"{"visitor":"cannot/be"}"#,
        ] {
            let folder = temporaryFolder()
            for name in ["visit.json", "flags.json", "crash/scope.json", "crash/images.json", "crash/exception.json", "crash/signal.txt"] {
                let file = folder.appendingPathComponent(name)
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(text.utf8).write(to: file)
            }
            let transport = FakeTransport()
            let client = started(transport, folder: folder) { $0.captureCrashes = true }
            client.log(.info, "goes", nil)
            let sent = await client.flush(timeout: 60)
            XCTAssertTrue(sent, text)
            XCTAssertEqual(transport.to("/v1/logs").count, 1, text)
            XCTAssertTrue(transport.to("/api/1/envelope").isEmpty, text)
            _ = await client.close(timeout: 1)
        }
    }

    /// The images file is read at launch: if a number in it took the app down, the app would never open again.
    func testImagesWithImpossibleNumbers() throws {
        let store = CrashStore(folder: temporaryFolder())
        let images = [-1, 1e300, 1e19, 4096].map { size in
            JSON.object([
                ("code_file", .string("/app/Shop")), ("image_addr", .string("0xfffffffffffffff0")), ("image_size", .double(size)),
            ])
        }
        try Data(JSON.array(images).text.utf8).write(to: store.folder.appendingPathComponent("images.json"))
        store.recordUncaught(type: "NSRangeException", value: "", addresses: [0xffff_ffff_ffff_fff8, 0x10])
        let event = try XCTUnwrap(store.event(id: "1", sdk: Client.sdk))
        let frames = event["exception"]?["values"]?.array?.first?["stacktrace"]?["frames"]?.array
        XCTAssertEqual(frames?.last?["package"]?.string, "/app/Shop")
        XCTAssertNil(frames?.first?["package"])
        XCTAssertNotNil(JSON.parse(event.text))
    }

    /// Only the first items go out: the rest must not cost the app anything.
    func testAnEnormousListDoesNotHoldTheApp() {
        let list = Array(repeating: ["a": 1], count: 200_000)
        let started = DispatchTime.now().uptimeNanoseconds
        XCTAssertEqual(JSON.from(["list": list])["list"]?.array?.count, Redact.maxItems * 2)
        XCTAssertLessThan(Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6, 200)
    }
}
