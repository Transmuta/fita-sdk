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

    private func flush(_ lane: Lane, _ timeout: TimeInterval = 5) -> Bool {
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
        XCTAssertTrue(flush(second, 1))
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
        XCTAssertTrue(eventually(10) { recorder.sent.count == 1 })
        try FileManager.default.removeItem(at: folder)
        queue.push("new", priority: 1)
        XCTAssertTrue(flush(queue, 20))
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
}
