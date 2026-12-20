import FitaCrash
import Foundation
import XCTest

@testable import Fita

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

final class CrashTests: XCTestCase {
    func testSignalRecordRoundTrip() throws {
        let folder = temporaryFolder()
        let file = folder.appendingPathComponent("signal.txt")
        let fd = open(file.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        fita_crash_write_record(fd, SIGSEGV, 1, 0x10, 0xABCDEF)
        close(fd)
        let record = try XCTUnwrap(CrashStore.parseSignal(file))
        XCTAssertEqual(record.signal, SIGSEGV)
        XCTAssertEqual(record.code, 1)
        XCTAssertEqual(record.frames.first, 0xABCDEF, "the address of where it broke comes first")
        XCTAssertGreaterThan(record.frames.count, 1)
        XCTAssertNotNil(record.time)
        XCTAssertEqual(CrashStore.signalName(SIGSEGV), "SIGSEGV")
    }

    func testCutRecordStillCounts() throws {
        let folder = temporaryFolder()
        let file = folder.appendingPathComponent("signal.txt")
        try Data("fita-crash 1\nsignal 6\ncode 0\nframe 0x10\nfra".utf8).write(to: file)
        XCTAssertEqual(CrashStore.parseSignal(file)?.signal, SIGABRT)
        try Data("something else\nsignal 6\n".utf8).write(to: file)
        XCTAssertNil(CrashStore.parseSignal(file))
        try Data().write(to: file)
        XCTAssertNil(CrashStore.parseSignal(file))
    }

    func testExceptionWinsOverTheAbortThatFollows() throws {
        let store = CrashStore(folder: temporaryFolder())
        store.saveScope(.object([("env", .string("staging")), ("release", .string("3.1.0")), ("user", .object([("id", .string("u_1"))]))]))
        store.recordUncaught(type: "NSRangeException", value: "index 3 out of 0...2", addresses: [0x30, 0x20, 0x10])
        let signal = store.folder.appendingPathComponent("signal.txt")
        let fd = open(signal.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        fita_crash_write_record(fd, SIGABRT, 0, 0, 0)
        close(fd)

        let id = try XCTUnwrap(store.pendingId())
        let event = try XCTUnwrap(store.event(id: id, sdk: Client.sdk))
        XCTAssertNotNil(id.range(of: "^[0-9a-f]{32}$", options: .regularExpression), id)
        XCTAssertEqual(event["event_id"]?.string, id)
        let value = event["exception"]?["values"]?.array?.last
        XCTAssertEqual(value?["type"]?.string, "NSRangeException")
        XCTAssertEqual(value?["mechanism"]?["type"]?.string, "nsexception")
        XCTAssertEqual(value?["stacktrace"]?["frames"]?.array?.compactMap { $0["instruction_addr"]?.string }, ["0x10", "0x20", "0x30"])
        XCTAssertEqual(event["environment"]?.string, "staging")
        XCTAssertEqual(event["release"]?.string, "3.1.0")
        XCTAssertEqual(event["user"]?["id"]?.string, "u_1")
        XCTAssertEqual(store.pendingId(), id, "stays until discard, with the same id")
        store.discard()
        XCTAssertNil(store.pendingId(), "only once")
    }

    func testSignalOnlyCrash() throws {
        let store = CrashStore(folder: temporaryFolder())
        let signal = store.folder.appendingPathComponent("signal.txt")
        let message = "Fatal error: Unexpectedly found nil"
        try Data("fita-crash 1\nsignal 5\ncode 1\naddr 0x0\ntime 1765850000\nframe 0x1a\nmessage \(message)\nend\n".utf8).write(to: signal)
        let id = try XCTUnwrap(store.pendingId())
        let event = try XCTUnwrap(store.event(id: id, sdk: Client.sdk))
        XCTAssertNotNil(id.range(of: "^[0-9a-f]{32}$", options: .regularExpression), id)
        XCTAssertEqual(event["event_id"]?.string, id)
        let value = event["exception"]?["values"]?.array?.last
        XCTAssertEqual(value?["type"]?.string, "SIGTRAP")
        XCTAssertEqual(value?["value"]?.string, "Fatal error: Unexpectedly found nil")
        XCTAssertEqual(value?["mechanism"]?["type"]?.string, "signal")
        XCTAssertEqual(value?["mechanism"]?["handled"], .bool(false))
        XCTAssertEqual(event["timestamp"]?.number, 1_765_850_000)
    }

    // MARK: - From the recording to the queue

    private func start(_ transport: FakeTransport, _ folder: URL, _ change: (inout FitaOptions) -> Void = { _ in }) -> Client {
        let client = makeClient(transport: transport)
        client.start(
            key: publicKey,
            options: options(folder) {
                $0.captureCrashes = true
                change(&$0)
            })
        return client
    }

    private static let signalRecord = "fita-crash 1\nsignal 11\ncode 1\naddr 0x0\ntime 1765850000\nframe 0x1a\nend\n"

    /// A folder in which the app crashed, with the user from that time.
    private func crashed(_ record: String = signalRecord) throws -> (folder: URL, signal: URL) {
        let folder = temporaryFolder()
        let store = CrashStore(folder: folder)
        store.saveScope(.object([("user", .object([("id", .string("u_crashed"))]))]))
        let signal = store.folder.appendingPathComponent("signal.txt")
        try Data(record.utf8).write(to: signal)
        return (folder, signal)
    }

    private func offline() -> FakeTransport {
        let transport = FakeTransport()
        transport.answer("/api/1/envelope", .retry(after: nil))
        return transport
    }

    /// The app closed with the envelope already in the queue and the record still in the folder.
    func testACrashAlreadyInTheQueueIsNotQueuedAgain() async throws {
        let (folder, signal) = try crashed()
        let first = start(offline(), folder)
        XCTAssertNotEqual(try String(contentsOf: signal, encoding: .utf8), CrashTests.signalRecord, "once queued, the record is removed")
        _ = await first.close(timeout: 0.1)
        try Data(CrashTests.signalRecord.utf8).write(to: signal)

        let online = FakeTransport()
        let second = start(online, folder)
        _ = await second.flush(timeout: 60)
        XCTAssertEqual(online.to("/api/1/envelope").count, 1)
        _ = await second.close(timeout: 1)
        XCTAssertNil(CrashStore(folder: folder).pendingId())
    }

    /// With nowhere to write the envelope, the record stays as it was, and the next launch sends it.
    func testTheRecordStaysUntilTheCrashIsInTheQueue() async throws {
        let (folder, signal) = try crashed()
        let blocked = folder.appendingPathComponent("queue")
        try Data("a file in place of the folder".utf8).write(to: blocked)
        let first = start(offline(), folder)
        first.identify("u_other", email: nil, company: nil)
        _ = await first.close(timeout: 0.1)
        XCTAssertEqual(try String(contentsOf: signal, encoding: .utf8), CrashTests.signalRecord)

        try FileManager.default.removeItem(at: blocked)
        let online = FakeTransport()
        let second = start(online, folder)
        _ = await second.flush(timeout: 60)
        let sent = online.to("/api/1/envelope")
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.envelopeEvent?["exception"]?["values"]?.array?.last?["type"]?.string, "SIGSEGV")
        _ = await second.close(timeout: 1)
        XCTAssertNil(CrashStore(folder: folder).pendingId())
    }

    /// A `beforeSend` that holds the crash, or gives it another id, does not make it come back on every launch.
    func testTheAppDecidesAboutTheCrashOnce() async throws {
        for hold in [true, false] {
            let (folder, _) = try crashed()
            let transport = FakeTransport()
            let client = start(transport, folder) { o in
                o.beforeSend = { item in
                    var changed = item
                    changed.data["event_id"] = UUID().uuidString
                    return hold && item.kind == .error ? nil : changed
                }
            }
            XCTAssertNil(CrashStore(folder: folder).pendingId())
            _ = await client.flush(timeout: 60)
            XCTAssertEqual(transport.to("/api/1/envelope").count, hold ? 0 : 1)
            _ = await client.close(timeout: 1)
        }
    }

    /// Whatever closes the app in the middle of the attempt cannot close it on every launch.
    func testACrashThatNeverGetsThroughIsDroppedAfterThreeTries() async throws {
        let (folder, _) = try crashed()
        let store = CrashStore(folder: folder)
        for _ in 0..<3 { XCTAssertTrue(store.beginAttempt()) }
        let transport = FakeTransport()
        let client = start(transport, folder)
        XCTAssertNil(store.pendingId())
        _ = await client.flush(timeout: 60)
        XCTAssertTrue(transport.to("/api/1/envelope").isEmpty)
        _ = await client.close(timeout: 1)
        XCTAssertTrue(store.beginAttempt(), "the next crash starts from zero")
    }

    #if os(Linux)
    /// The real crash, in a child process: an access to an invalid address (SIGSEGV) and a `fatalError`
    /// (Swift's trap instruction). The child dies by the signal, as it would die without the SDK, and the
    /// next `start` sends what it recorded.
    func testRealCrashInAChildProcess() async throws {
        if ProcessInfo.processInfo.environment["FITA_CRASH_CHILD"] != nil { throw XCTSkip("this is the child") }
        for (kind, expected) in [("segv", "SIGSEGV"), ("fatal", "SIGILL|SIGTRAP")] {
            let folder = temporaryFolder()
            let child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            child.arguments = ["FitaTests.CrashChild/testCrashHere"]
            var environment = ProcessInfo.processInfo.environment
            environment["FITA_CRASH_CHILD"] = kind
            environment["FITA_CRASH_DIR"] = folder.path
            environment["SWIFT_BACKTRACE"] = "enable=no"
            child.environment = environment
            child.standardOutput = FileHandle.nullDevice
            child.standardError = FileHandle.nullDevice
            try child.run()
            child.waitUntilExit()
            XCTAssertEqual(child.terminationReason, .uncaughtSignal, kind)

            let transport = FakeTransport()
            let client = makeClient(transport: transport)
            client.start(key: publicKey, options: options(folder) { $0.captureCrashes = true })
            _ = await client.flush(timeout: 60)
            let event = try XCTUnwrap(transport.to("/api/1/envelope").first?.envelopeEvent, kind)
            let value = event["exception"]?["values"]?.array?.last
            XCTAssertNotNil(
                value?["type"]?.string?.range(of: "^(\(expected))$", options: .regularExpression), "\(kind): \(String(describing: value))")
            XCTAssertEqual(value?["mechanism"]?["type"]?.string, "signal")
            XCTAssertGreaterThan(value?["stacktrace"]?["frames"]?.array?.count ?? 0, 3)
            XCTAssertEqual(event["user"]?["id"]?.string, "u_child")
            _ = await client.close(timeout: 1)
        }
    }
    #endif
}

#if os(Linux)
/// The child of the test above: it only does something when the parent asks, through the environment.
final class CrashChild: XCTestCase {
    func testCrashHere() async {
        let environment = ProcessInfo.processInfo.environment
        guard let kind = environment["FITA_CRASH_CHILD"], let folder = environment["FITA_CRASH_DIR"] else { return }
        let client = makeClient(transport: FakeTransport())
        client.start(key: publicKey, options: options(URL(fileURLWithPath: folder)) { $0.captureCrashes = true })
        client.identify("u_child", email: nil, company: nil)
        client.waitIdle()
        if kind == "segv" {
            UnsafeMutablePointer<Int>(bitPattern: 8)!.pointee = 1
        } else {
            fatalError("crashed in the child")
        }
    }
}
#endif
