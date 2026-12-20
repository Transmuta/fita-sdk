import FitaCrash
import Foundation
import XCTest

@testable import Fita

/// The error: how each type is described, what `beforeSend` can do with it, and the images in the stack.
final class CaptureTests: XCTestCase {
    private func started(_ transport: FakeTransport, console: Console = Console(), change: (inout FitaOptions) -> Void = { _ in }) -> Client
    {
        let client = makeClient(transport: transport, console: console)
        client.start(key: publicKey, options: options(temporaryFolder(), change))
        return client
    }

    private struct Declined: LocalizedError {
        var errorDescription: String? { "card declined" }
    }

    private struct WithInfo: CustomNSError {
        var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: "from userInfo"] }
    }

    private enum OrderError: Error { case outOfStock }

    private final class Cyclic: NSError, @unchecked Sendable {
        override var userInfo: [String: Any] { [NSUnderlyingErrorKey: self] }
    }

    func testEveryKindOfErrorSaysWhatItIs() {
        XCTAssertEqual(ErrorReport.describe(Declined()).value, "card declined")
        XCTAssertTrue(ErrorReport.describe(Declined()).type.hasSuffix("Declined"))
        XCTAssertEqual(ErrorReport.describe(WithInfo()).value, "from userInfo")
        XCTAssertEqual(ErrorReport.describe(OrderError.outOfStock).value, "outOfStock")
        let plain = ErrorReport.describe(NSError(domain: "Database", code: 7, userInfo: [NSLocalizedDescriptionKey: "unreachable"]))
        XCTAssertEqual(plain.type, "Database 7")
        XCTAssertEqual(plain.value, "unreachable")
        XCTAssertFalse(ErrorReport.describe(NSError(domain: "Database", code: 7)).value.isEmpty)
    }

    func testAnErrorThatCausesItselfEndsTheChain() {
        XCTAssertEqual(ErrorReport.chain(Cyclic(domain: "cycle", code: 1)).count, 1)
    }

    func testBeforeSendMayHoldOrChangeTheError() async throws {
        let holding = FakeTransport()
        let client = started(holding) { $0.beforeSend = { $0.kind == .error ? nil : $0 } }
        XCTAssertNil(client.captureError(OrderError.outOfStock, nil), "held, there is no id to show")
        _ = await client.flush(timeout: 60)
        XCTAssertTrue(holding.to("/api/1/envelope").isEmpty)
        _ = await client.close(timeout: 1)

        // an event without an id, which `beforeSend` rebuilt, goes out with the id the app received
        let transport = FakeTransport()
        let changing = started(transport) { o in
            o.beforeSend = { item in
                var changed = item
                changed.data["event_id"] = nil
                return changed
            }
        }
        let id = try XCTUnwrap(changing.captureError(OrderError.outOfStock, nil))
        _ = await changing.flush(timeout: 60)
        let envelope = try XCTUnwrap(transport.to("/api/1/envelope").first)
        XCTAssertEqual(envelope.envelopeEvent?["event_id"]?.string, id)
        XCTAssertEqual(JSON.parse(String(envelope.body.prefix { $0 != "\n" }))?["event_id"]?.string, id)
        _ = await changing.close(timeout: 1)
    }

    func testInDevelopmentTheErrorStaysInTheConsole() async {
        let transport = FakeTransport()
        let console = Console()
        let client = started(transport, console: console) { $0.env = "development" }
        XCTAssertNotNil(client.captureError(OrderError.outOfStock, ["senha": "must-not-leak"]))
        client.track("purchased", nil)
        _ = await client.flush(timeout: 1)
        XCTAssertTrue(transport.to("/api/1/envelope").isEmpty)
        XCTAssertTrue(console.all.contains { $0.hasPrefix("[fita] error (development, not sent)") })
        XCTAssertTrue(console.all.contains { $0.hasPrefix("[fita] event (development, not sent)") })
        XCTAssertFalse(console.all.contains { $0.contains("must-not-leak") })
        _ = await client.close(timeout: 1)
    }

    /// A stack without the images cannot be translated into names: each frame says which one it came from, and only the used ones go.
    func testFramesKnowTheirImage() throws {
        let app = ErrorReport.Image(name: "/app/Shop", address: 0x1000, size: 0x1000, vmaddr: 0x10, uuid: UUID().uuidString)
        let kit = ErrorReport.Image(name: "/kit/UIKit", address: 0x8000, size: 0x1000, vmaddr: 0, uuid: nil)
        let unused = ErrorReport.Image(name: "/kit/Another", address: 0x20000, size: 0x10, vmaddr: 0, uuid: nil)
        for image in [app, kit] { XCTAssertEqual(ErrorReport.Image(json: image.json), image, "goes to disk and back") }
        XCTAssertNil(ErrorReport.Image(json: .object([("code_file", .string("x"))])))

        let images = [app, kit, unused]
        let stack: [UInt] = [0x1fff, 0x8000, 0x2000]
        let value = ErrorReport.decorate(.object([]), addresses: stack, images: images, handled: true, mechanism: "generic")
        let frames = try XCTUnwrap(value["stacktrace"]?["frames"]?.array)
        XCTAssertEqual(frames.map { $0["module"]?.string }, [nil, "UIKit", "Shop"], "the newest last")
        XCTAssertEqual(frames.map { $0["in_app"]?.bool }, [false, false, true])
        XCTAssertEqual(frames.last?["image_addr"]?.string, "0x1000")

        let event = ErrorReport.event(
            id: "1", time: 1, level: "error", values: [value], scope: .object([]), sdk: Client.sdk, images: images, stack: stack
        )
        XCTAssertEqual(event["debug_meta"]?["images"]?.array?.map { $0["code_file"]?.string }, ["/app/Shop", "/kit/UIKit"])
        XCTAssertEqual(event["environment"]?.string, "production")
    }

    func testAFullQueueOnTheDeviceIsSaid() async {
        let transport = FakeTransport()
        transport.answer("/api/1/envelope", .retry(after: 60))
        let console = Console()
        let client = started(transport, console: console)
        let text = String(repeating: "x", count: 30_000)
        for _ in 0..<40 { _ = client.captureError(OrderError.outOfStock, ["text": text]) }
        client.waitIdle()
        XCTAssertEqual(console.all.filter { $0.contains("errors: the queue on the device is full") }.count, 1, "\(console.all)")
        _ = await client.close(timeout: 0.1)
    }

    /// The start of the stack belongs to the SDK: `skip` removes the frames it knows, and never the caller's.
    func testTheStackKeepsWhoCalled() throws {
        let transport = FakeTransport()
        let client = started(transport)
        let below = Array(ErrorReport.currentStack(skip: 0).map(ErrorReport.hex).reversed())
        // outside XCTAssert: on a Mac, it puts about ten frames of its own between this test and the SDK
        let id = client.captureError(OrderError.outOfStock, nil)
        XCTAssertNotNil(id)
        XCTAssertTrue(eventually { !transport.to("/api/1/envelope").isEmpty })
        let event = transport.to("/api/1/envelope").first?.envelopeEvent
        let frames = event?["exception"]?["values"]?.array?.last?["stacktrace"]?["frames"]?.array ?? []
        let got = frames.compactMap { $0["instruction_addr"]?.string }
        // the two stacks are the same up to this test, which calls from two different lines
        let common = zip(below, got).prefix { $0 == $1 }.count
        let sizes = "common \(common), from here \(below.count), from the error \(got.count)"
        XCTAssertGreaterThan(common, 0, sizes)
        XCTAssertGreaterThan(got.count, common, "the frame of this test is there: \(sizes)")
        XCTAssertLessThanOrEqual(got.count - common, 8, "and almost nothing from the SDK after it: \(sizes)")
    }

    // MARK: - The signal

    /// Another crash SDK already had the signal: it still receives it, after our record.
    func testTheSignalGoesBackToWhoHadIt() throws {
        CaptureTests.received.withLock { $0 = 0 }
        let before = signal(SIGSYS) { _ in CaptureTests.received.withLock { $0 += 1 } }
        defer { signal(SIGSYS, before) }
        let store = CrashStore(folder: temporaryFolder())
        XCTAssertTrue(store.install())
        XCTAssertTrue(store.install(), "turning on again does not open another file")
        raise(SIGSYS)
        XCTAssertEqual(CaptureTests.received.withLock { $0 }, 1)
        // the signal has already gone back to whoever had it: the second one does not go through us
        raise(SIGSYS)
        XCTAssertEqual(CaptureTests.received.withLock { $0 }, 2)
        store.uninstall()
        store.uninstall()

        let event = try XCTUnwrap(store.event(id: "1", sdk: Client.sdk))
        let value = event["exception"]?["values"]?.array?.first
        XCTAssertEqual(value?["type"]?.string, "SIGSYS")
        XCTAssertEqual(value?["value"]?.string, "the app closed on signal SIGSYS")
        XCTAssertEqual(value?["mechanism"]?["meta"]?["signal"]?["name"]?.string, "SIGSYS")
        XCTAssertEqual(event["level"]?.string, "fatal")
    }

    private static let received = Locked(0)

    func testSignalNames() {
        let names = [SIGABRT, SIGBUS, SIGFPE, SIGILL, SIGSEGV, SIGTRAP, SIGSYS, 99].map(CrashStore.signalName)
        XCTAssertEqual(names, ["SIGABRT", "SIGBUS", "SIGFPE", "SIGILL", "SIGSEGV", "SIGTRAP", "SIGSYS", "SIG99"])
    }

    func testAFolderThatCannotBeWrittenTurnsOnNothing() {
        let store = CrashStore(folder: URL(fileURLWithPath: "/dev/null/does-not-exist"))
        XCTAssertFalse(store.install())
        XCTAssertNil(store.pendingId())
        store.uninstall()
    }
}
