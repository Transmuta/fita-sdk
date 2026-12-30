import Foundation

/// A send queue (logs, events or errors), kept on disk to send without internet.
///
/// Gathers in memory and, every 1 s, 100 items or 60 KB (the cap on a public key request is 64 KB), writes the
/// batch to a file in the queue's folder and sends it. The file only leaves the folder when Fita confirms it (or
/// rejects it: a 4xx does not get better by repeating). Without a connection, it tries again in 1 s, 2 s, 4 s… up
/// to 5 min, respecting `Retry-After`, and the batch stays on the device for up to 24 h. When full, it throws away
/// `debug` first, then `info`; errors are the last to go. Everything runs in a background queue, which does not
/// hold up the app.
final class Lane: @unchecked Sendable {
    struct Options: Sendable {
        var maxItems = 100
        var maxBytes = 60 * 1024
        var maxBuffer = 2 * 1024 * 1024
        var interval: TimeInterval = 1
        var maxAge: TimeInterval = 24 * 60 * 60
        /// How many requests go at the same time.
        var atOnce = 1
        /// The least time between two requests, while there is more to send.
        var gap: TimeInterval = 0
        /// What the other queues leave for this one on the device, when they come first.
        var room: (@Sendable () -> Int)?
        /// Counts the work of this queue, for whoever has a budget.
        var meter: Meter?
    }

    /// Fita answers an error only once it is stored, about a second later, and each one is a request of its own: one at
    /// a time, a burst would still be here when iOS suspends the app (`errors_at_once_device` in
    /// `contract/sending.json`).
    static let errorsAtOnce = 4

    private struct Batch {
        let file: String
        let priority: Int
        let bytes: Int
        let created: Date
        let seq: Int
        /// The body, when it could not be written to disk.
        var body: String?
    }

    private let options: Options
    private let directory: URL?
    private let queue: DispatchQueue
    private let send: (String, @escaping @Sendable (SendResult) -> Void) -> Void
    private let wrap: ([String]) -> String
    private let onRefused: (Int, String) -> Void
    private let onDropped: (Int) -> Void
    private let now: () -> Date

    private var memory: [(text: String, priority: Int)] = []
    private var memoryBytes = 0
    private var batches: [Batch] = []
    /// The batches on their way, each with the round it left in.
    private var inFlight: [String: Int] = [:]
    /// Goes up with each failure: the requests that left together and fail together count as one.
    private var round = 0
    private var closed = false
    private var lastSent: DispatchTime?
    private let stored = Locked(0)
    private var backoff: TimeInterval = 0
    /// Waiting for the time to try again, counted on the system clock that only moves forward.
    private var waiting = false
    private var spillPending = false
    private var drainToken = 0
    private var seq = 0
    private var waiters: [Int: (Bool) -> Void] = [:]
    private var waiterSeq = 0

    init(
        name: String,
        options: Options,
        directory: URL?,
        wrap: @escaping ([String]) -> String,
        send: @escaping (String, @escaping @Sendable (SendResult) -> Void) -> Void,
        onRefused: @escaping (Int, String) -> Void,
        onDropped: @escaping (Int) -> Void = { _ in },
        now: @escaping () -> Date = Date.init
    ) {
        self.options = options
        self.directory = directory
        self.wrap = wrap
        self.send = send
        self.onRefused = onRefused
        self.onDropped = onDropped
        self.now = now
        queue = DispatchQueue(label: "sh.fita.lane.\(name)", qos: .utility)
        queue.async { self.load() }
    }

    // MARK: - What the client calls

    /// Sends what was left from the previous launch. Separate from `init`, for whoever needs to look at the queue
    /// before it moves (`contains`).
    func start() {
        queue.async { self.drain() }
    }

    /// How many bytes it has on the device. From any thread.
    var bytes: Int { stored.withLock { $0 } }

    /// Work of this queue's own, which counts for whoever has a budget.
    private func work(_ body: @escaping @Sendable () -> Void) {
        queue.async {
            guard let meter = self.options.meter else { return body() }
            meter.measure(body)
        }
    }

    /// One more item, already as text. `priority`: 0 debug, 1 info, 2 warning, 3 error.
    func push(_ text: String, priority: Int) {
        work {
            guard !self.closed else { return }
            self.memory.append((text, priority))
            self.memoryBytes += text.utf8.count
            if self.memory.count >= self.options.maxItems || self.memoryBytes >= self.options.maxBytes || self.options.interval <= 0 {
                self.spill()
                self.drain()
            } else if !self.spillPending {
                self.spillPending = true
                self.queue.asyncAfter(deadline: .now() + self.options.interval) {
                    self.spillPending = false
                    self.spill()
                    self.drain()
                }
            }
        }
    }

    /// An item written to the device before returning, and sent. `false` if it could not be written: it stays only in
    /// memory, and goes out if there is time.
    func store(_ text: String, priority: Int) -> Bool {
        queue.sync {
            guard !closed else { return false }
            let stored = save(wrap([text]), priority: priority)
            enforce()
            drain()
            return stored
        }
    }

    /// Whether a batch in the queue has this text.
    func contains(_ text: String) -> Bool {
        queue.sync { batches.contains { body(of: $0)?.contains(text) ?? false } }
    }

    /// Writes what is in memory and sends it, waiting for up to `timeout`. `true` if the queue emptied.
    func flush(timeout: TimeInterval, completion: @escaping @Sendable (Bool) -> Void) {
        queue.async {
            self.spill()
            if self.batches.isEmpty && self.inFlight.isEmpty {
                completion(true)
                return
            }
            self.waiterSeq += 1
            let id = self.waiterSeq
            self.waiters[id] = completion
            // flush tries now, without waiting for the backoff to end
            self.waiting = false
            self.drainToken += 1
            self.drain()
            self.queue.asyncAfter(deadline: .now() + timeout.safeDelay) {
                if let waiter = self.waiters.removeValue(forKey: id) { waiter(false) }
            }
        }
    }

    /// Writes to disk what is still in memory, without sending (the app going to the background).
    func persist() {
        queue.async { self.spill() }
    }

    /// Throws everything away, from memory and from the disk. What is already on its way may still arrive.
    func clear() {
        queue.async {
            self.memory = []
            self.memoryBytes = 0
            self.batches = []
            self.stored.withLock { $0 = 0 }
            if let folder = self.directory { try? FileManager.default.removeItem(at: folder) }
            self.finished()
        }
    }

    /// Neither accepts nor sends anything more, nor tries again: what is already in the queue stays for the next launch.
    func close() {
        queue.async { self.closed = true }
    }

    /// Waits for the background queue to finish what it has already received (for the tests).
    func sync() {
        queue.sync {}
    }

    var pendingCount: Int {
        queue.sync { batches.count + (memory.isEmpty ? 0 : 1) }
    }

    // MARK: - The disk

    private func load() {
        guard let folder = directory else { return }
        let manager = FileManager.default
        try? manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let names = (try? manager.contentsOfDirectory(atPath: folder.path)) ?? []
        let oldest = now().addingTimeInterval(-options.maxAge)
        for file in names {
            let url = folder.appendingPathComponent(file)
            guard let batch = Lane.parse(file: file, size: Lane.size(of: url)), batch.created >= oldest else {
                try? manager.removeItem(at: url)
                continue
            }
            batches.append(batch)
            seq = max(seq, batch.seq &+ 1)
        }
        batches.sort { ($0.created, $0.seq) < ($1.created, $1.seq) }
    }

    private static func size(of url: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
    }

    /// `<ms>-<seq>-<priority>.fita`
    private static func parse(file: String, size: Int) -> Batch? {
        guard file.hasSuffix(".fita") else { return nil }
        let parts = file.dropLast(5).split(separator: "-")
        guard parts.count == 3, let ms = Int64(parts[0]), let seq = Int(parts[1]), let priority = Int(parts[2]), size > 0 else {
            return nil
        }
        return Batch(
            file: file, priority: priority, bytes: size, created: Date(timeIntervalSince1970: Double(ms) / 1000), seq: seq, body: nil)
    }

    private func spill() {
        guard !memory.isEmpty else { return }
        let items = memory
        memory = []
        memoryBytes = 0
        for priority in 0...3 {
            var chunk: [String] = []
            var size = 0
            func write() {
                guard !chunk.isEmpty else { return }
                save(wrap(chunk), priority: priority)
                chunk = []
                size = 0
            }
            for item in items where item.priority == priority {
                let length = item.text.utf8.count
                if !chunk.isEmpty && (chunk.count >= options.maxItems || size + length > options.maxBytes) { write() }
                chunk.append(item.text)
                size += length
            }
            write()
        }
        enforce()
    }

    /// One more batch, in a file. `false` if it could not be written, and it stayed in memory.
    @discardableResult
    private func save(_ body: String, priority: Int) -> Bool {
        let created = now()
        let ms = Int64(created.timeIntervalSince1970 * 1000)
        let file = "\(ms)-\(seq)-\(priority).fita"
        var batch = Batch(file: file, priority: priority, bytes: body.utf8.count, created: created, seq: seq, body: nil)
        seq &+= 1
        if let folder = directory {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data(body.utf8).write(to: folder.appendingPathComponent(file), options: .atomic)
            } catch {
                batch.body = body
            }
        } else {
            batch.body = body
        }
        batches.append(batch)
        return batch.body == nil
    }

    private func remove(at index: Int) {
        let batch = batches.remove(at: index)
        if batch.body == nil, let folder = directory { try? FileManager.default.removeItem(at: folder.appendingPathComponent(batch.file)) }
    }

    /// The old batches go; and, above the cap, the ones with the lowest priority, from the oldest to the newest, down
    /// to 90% of it.
    private func enforce() {
        var dropped = 0
        let oldest = now().addingTimeInterval(-options.maxAge)
        while let index = batches.firstIndex(where: { $0.created < oldest && inFlight[$0.file] == nil }) {
            remove(at: index)
            dropped += 1
        }
        var total = batches.reduce(0) { $0 + $1.bytes }
        let maxBuffer = min(options.maxBuffer, options.room?() ?? .max)
        if total > maxBuffer {
            let target = maxBuffer * 9 / 10
            for priority in 0...3 where total > target {
                while total > target,
                    let index = batches.firstIndex(where: { $0.priority == priority && inFlight[$0.file] == nil })
                {
                    total -= batches[index].bytes
                    remove(at: index)
                    dropped += 1
                }
            }
        }
        stored.withLock { $0 = total }
        if dropped > 0 { onDropped(dropped) }
    }

    // MARK: - Sending

    private func retry(after delay: TimeInterval) {
        drainToken += 1
        let token = drainToken
        waiting = true
        queue.asyncAfter(deadline: .now() + delay.safeDelay) {
            guard token == self.drainToken else { return }
            self.waiting = false
            self.drain()
        }
    }

    private func drain() {
        guard !closed, !waiting else { return }
        enforce()
        if options.gap > 0, let lastSent, !batches.isEmpty, inFlight.isEmpty {
            let left = options.gap - Double(DispatchTime.now().uptimeNanoseconds - lastSent.uptimeNanoseconds) / 1e9
            if left > 0 { return retry(after: left) }
        }
        // after a failure, a single request finds out whether Fita is back
        while inFlight.count < (backoff > 0 ? 1 : options.atOnce), let index = batches.firstIndex(where: { inFlight[$0.file] == nil }) {
            guard let body = body(of: batches[index]) else {
                // the file is gone: iOS clears `Library/Caches` when space runs out
                remove(at: index)
                continue
            }
            let file = batches[index].file
            inFlight[file] = round
            lastSent = .now()
            send(body) { result in
                self.work { self.sent(file: file, result: result) }
            }
        }
        finished()
    }

    private func body(of batch: Batch) -> String? {
        if let body = batch.body { return body }
        return directory.flatMap { FileManager.default.contents(atPath: $0.appendingPathComponent(batch.file).path) }
            .map { String(decoding: $0, as: UTF8.self) }
    }

    private func sent(file: String, result: SendResult) {
        let left = inFlight.removeValue(forKey: file)
        let index = batches.firstIndex { $0.file == file }
        defer { count() }
        switch result {
        case .ok:
            if let index { remove(at: index) }
            backoff = 0
        case .refused(let status, let code):
            if let index { remove(at: index) }
            backoff = 0
            onRefused(status, code)
        case .retry(let after):
            if left == round {
                round += 1
                backoff = min(SendResult.maxBackoff, backoff == 0 ? 1 : backoff * 2)
                retry(after: after ?? backoff)
            }
        }
        drain()
    }

    private func count() {
        let total = batches.reduce(0) { $0 + $1.bytes }
        stored.withLock { $0 = total }
    }

    private func finished() {
        guard memory.isEmpty, batches.isEmpty, inFlight.isEmpty else { return }
        let done = waiters
        waiters = [:]
        for waiter in done.values { waiter(true) }
    }
}
