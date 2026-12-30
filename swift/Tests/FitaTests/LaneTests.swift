import Foundation
import XCTest

@testable import Fita

final class LaneTests: XCTestCase {
    private final class Recorder: @unchecked Sendable {
        let lock = NSLock()
        var bodies: [String] = []
        var results: [SendResult] = []
        var refused: [(Int, String)] = []
        var dropped = 0

        func next() -> SendResult {
            lock.lock()
            defer { lock.unlock() }
            return results.isEmpty ? .ok(Data()) : results.removeFirst()
        }

        func add(_ body: String) {
            lock.lock()
            bodies.append(body)
            lock.unlock()
        }

        var sent: [String] {
            lock.lock()
            defer { lock.unlock() }
            return bodies
        }
    }

    private func lane(
        _ recorder: Recorder, folder: URL? = temporaryFolder(), clock: Clock = Clock(), change: (inout Lane.Options) -> Void = { _ in }
    ) -> Lane {
        var options = Lane.Options()
        options.interval = 0.05
        change(&options)
        let lane = Lane(
            name: "test", options: options, directory: folder, wrap: { "[\($0.joined(separator: ","))]" },
            send: { body, done in
                recorder.add(body)
                let result = recorder.next()
                DispatchQueue.global().async { done(result) }
            },
            onRefused: { status, code in
                recorder.lock.lock()
                recorder.refused.append((status, code))
                recorder.lock.unlock()
            },
            onDropped: { count in
                recorder.lock.lock()
                recorder.dropped += count
                recorder.lock.unlock()
            },
            now: clock.now
        )
        lane.start()
        return lane
    }

    private func flush(_ lane: Lane, _ timeout: TimeInterval = 60) -> Bool {
        let done = expectation(description: "flush")
        let box = Box()
        lane.flush(timeout: timeout) { ok in
            box.value = ok
            done.fulfill()
        }
        wait(for: [done], timeout: timeout + 2)
        return box.value
    }

    private final class Box: @unchecked Sendable {
        var value = false
    }

    func testBatchesBySizeAndCount() {
        let recorder = Recorder()
        let queue = lane(recorder) { $0.maxItems = 3 }
        for i in 0..<7 { queue.push("\(i)", priority: 1) }
        XCTAssertTrue(flush(queue))
        XCTAssertEqual(recorder.sent, ["[0,1,2]", "[3,4,5]", "[6]"])
    }

    func testRetriesWithBackoffAndRespectsRetryAfter() {
        let recorder = Recorder()
        recorder.results = [.retry(after: 0.2), .ok(Data())]
        let queue = lane(recorder)
        queue.push("a", priority: 1)
        let started = Date()
        XCTAssertTrue(eventually { recorder.sent.count == 2 })
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.2)
        XCTAssertEqual(recorder.sent, ["[a]", "[a]"])
        // the item leaves the queue after the answer, not when the send starts
        XCTAssertTrue(eventually { queue.pendingCount == 0 })
    }

    func testRefusalIsNotRepeated() {
        let recorder = Recorder()
        recorder.results = [.refused(status: 401, code: "invalid_key")]
        let queue = lane(recorder)
        queue.push("a", priority: 1)
        XCTAssertTrue(flush(queue))
        XCTAssertEqual(recorder.sent.count, 1)
        XCTAssertEqual(recorder.refused.first?.1, "invalid_key")
    }

    func testFullQueueDropsDebugFirstAndErrorsLast() {
        let recorder = Recorder()
        recorder.results = Array(repeating: .retry(after: 60), count: 50)
        let folder = temporaryFolder()
        let queue = lane(recorder, folder: folder) { o in
            o.maxItems = 1
            o.maxBuffer = 100
            o.interval = 0
        }
        let payload = String(repeating: "x", count: 18)
        queue.push("e\(payload)", priority: 3)
        for i in 0..<3 { queue.push("d\(i)\(payload)", priority: 0) }
        for i in 0..<3 { queue.push("i\(i)\(payload)", priority: 1) }
        queue.sync()
        XCTAssertTrue(eventually { recorder.dropped > 0 })
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let bodies = files.compactMap { FileManager.default.contents(atPath: folder.appendingPathComponent($0).path) }
            .map { String(decoding: $0, as: UTF8.self) }
        XCTAssertTrue(bodies.contains { $0.contains("e\(payload)") }, "the error is the last to go")
        XCTAssertFalse(bodies.contains { $0.hasPrefix("[d") }, "debug goes first: \(bodies)")
    }

    func testOldBatchesExpireAfterADay() {
        let clock = Clock()
        let folder = temporaryFolder()
        let recorder = Recorder()
        recorder.results = [.retry(after: 600)]
        let first = lane(recorder, folder: folder, clock: clock) { $0.interval = 0 }
        first.push("old", priority: 1)
        first.sync()
        XCTAssertTrue(eventually { recorder.sent.count == 1 })

        clock.advance(25 * 60 * 60)
        let later = Recorder()
        let second = lane(later, folder: folder, clock: clock)
        XCTAssertTrue(flush(second))
        XCTAssertTrue(later.sent.isEmpty, "the batch from more than 24 h ago does not go out")
        XCTAssertEqual(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).count, 0)
    }

    func testWorksWithoutDisk() {
        let recorder = Recorder()
        let queue = lane(recorder, folder: URL(fileURLWithPath: "/dev/null/does-not-exist"))
        queue.push("a", priority: 1)
        XCTAssertTrue(flush(queue))
        XCTAssertEqual(recorder.sent, ["[a]"])
    }

    /// iOS cleared `Library/Caches` with the app open: the batches no longer exist, and the new one goes out.
    func testVanishedBatchesAreSkipped() throws {
        let folder = temporaryFolder()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        for i in 0..<300 { try Data("[1]".utf8).write(to: folder.appendingPathComponent("\(now)-\(i)-1.fita")) }
        let recorder = Recorder()
        recorder.results = [.retry(after: 600)]
        let queue = lane(recorder, folder: folder, clock: Clock())
        XCTAssertTrue(eventually { recorder.sent.count == 1 })
        try FileManager.default.removeItem(at: folder)
        queue.push("new", priority: 1)
        XCTAssertTrue(flush(queue))
        XCTAssertEqual(recorder.sent, ["[1]", "[new]"])
    }

    func testFilesThatAreNotBatchesAreRemoved() throws {
        let folder = temporaryFolder()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        // the largest sequence number: adding one to it would overflow the integer
        let names = ["\(now)-\(Int.max)-1.fita", "loose.txt", "a-b-c.fita", "\(now)-1.fita", "\(now)-2-1.fita"]
        for name in names { try Data((name.hasSuffix("-2-1.fita") ? "" : "[1]").utf8).write(to: folder.appendingPathComponent(name)) }
        let recorder = Recorder()
        let queue = lane(recorder, folder: folder, clock: Clock())
        queue.push("new", priority: 1)
        XCTAssertTrue(flush(queue))
        XCTAssertEqual(recorder.sent, ["[1]", "[new]"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    /// Four fail together: that is one failure, and then a single request finds out whether Fita is back.
    func testAfterAFailureOnlyOneGoes() {
        let recorder = Recorder()
        recorder.results = Array(repeating: .retry(after: nil), count: 4) + [.retry(after: nil)]
        let queue = lane(recorder) { o in
            o.maxItems = 1
            o.interval = 0
            o.atOnce = 4
        }
        for i in 0..<8 { queue.push("\(i)", priority: 3) }
        let started = Date()
        XCTAssertTrue(eventually { recorder.sent.count >= 5 })
        XCTAssertEqual(recorder.sent.prefix(5), ["[0]", "[1]", "[2]", "[3]", "[0]"])
        XCTAssertTrue(eventually { recorder.sent.count >= 6 })
        // 1 s after the four, 2 s after the one: growing once per request, the first wait alone would be 8 s
        let waited = Date().timeIntervalSince(started)
        XCTAssertGreaterThanOrEqual(waited, 2.9)
        XCTAssertLessThan(waited, 8)
        XCTAssertTrue(eventually { queue.pendingCount == 0 })
        XCTAssertEqual(recorder.sent.count, 13, "each one arrived once: \(recorder.sent)")
    }

    /// The four on their way may be stored in Fita already: a full queue drops the ones still waiting.
    func testAFullQueueDoesNotDropWhatIsOnItsWay() {
        let answers = Locked<[@Sendable (SendResult) -> Void]>([])
        let dropped = Locked(0)
        var options = Lane.Options()
        options.maxItems = 1
        options.interval = 0
        options.maxBuffer = 60
        options.atOnce = 4
        let queue = Lane(
            name: "test", options: options, directory: temporaryFolder(), wrap: { $0.first ?? "" },
            send: { _, done in answers.withLock { $0.append(done) } }, onRefused: { _, _ in },
            onDropped: { count in dropped.withLock { $0 += count } })
        for i in 0..<10 { queue.push("\(i)" + String(repeating: "x", count: 9), priority: 3) }
        queue.sync()
        XCTAssertEqual(answers.withLock { $0.count }, 4)
        XCTAssertGreaterThan(dropped.withLock { $0 }, 0)
        let before = queue.pendingCount
        for done in answers.withLock({ $0 }) { done(.ok(Data())) }
        XCTAssertTrue(eventually { queue.pendingCount == before - 4 }, "the four were still there to be confirmed")
    }

    /// The chunks of a recording: from what was kept, at most so many a minute.
    func testTheTimeBetweenTwoRequests() {
        let recorder = Recorder()
        let meter = Meter()
        let lane = lane(recorder) {
            $0.maxItems = 1
            $0.interval = 0
            $0.gap = 0.4
            $0.meter = meter
        }
        let start = Date()
        for i in 0..<3 { lane.push("\(i)", priority: 1) }
        XCTAssertTrue(eventually { recorder.sent.count == 3 })
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.75)
        XCTAssertEqual(recorder.sent, ["[0]", "[1]", "[2]"])
        XCTAssertTrue(eventually { lane.bytes == 0 })
        XCTAssertGreaterThan(meter.take(), 0)
        XCTAssertLessThan(meter.take(), 5)
    }

    /// What the queues that come first leave for this one.
    func testTheRoomTheOthersLeave() {
        let recorder = Recorder()
        recorder.results = Array(repeating: .retry(after: 60), count: 3)
        let room = Locked(1000)
        let lane = lane(recorder) {
            $0.maxItems = 1
            $0.interval = 0
            $0.room = { room.withLock { $0 } }
        }
        for _ in 0..<5 { lane.push(String(repeating: "a", count: 98), priority: 1) }
        XCTAssertEqual(lane.pendingCount, 5)
        XCTAssertEqual(lane.bytes, 500)
        room.withLock { $0 = 300 }
        lane.push(String(repeating: "b", count: 98), priority: 1)
        XCTAssertLessThanOrEqual(lane.pendingCount, 3)
        XCTAssertLessThanOrEqual(lane.bytes, 300)
    }
}
