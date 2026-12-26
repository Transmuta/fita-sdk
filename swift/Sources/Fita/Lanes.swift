import Foundation

/// The three send queues (logs, events and errors), each one with its own folder, cap and address. Together, they
/// keep up to 5 MB on the device.
struct Lanes {
    let logs: Lane
    let events: Lane
    let errors: Lane

    private var all: [Lane] { [logs, errors, events] }

    init(config: Config, transport: Transport, guardian: Guard, now: @escaping @Sendable () -> Date) {
        let folder = config.directory.appendingPathComponent("queue", isDirectory: true)
        func lane(
            _ name: String, _ label: String, _ options: Lane.Options, wrap: @escaping ([String]) -> String,
            request: @escaping (String) -> Outgoing
        ) -> Lane {
            Lane(
                name: name, options: options, directory: folder.appendingPathComponent(name), wrap: wrap,
                send: { body, done in transport.send(request(body), completion: done) },
                onRefused: { status, code in Lanes.refused(label, status: status, code: code, guardian) },
                onDropped: { count in
                    guardian.warn("dropped:\(label)", "\(label): the queue on the device is full, and \(count) batches were dropped.")
                },
                now: now
            )
        }
        func list(_ items: [String]) -> String { "[\(items.joined(separator: ","))]" }

        func gathered(maxBuffer: Int) -> Lane.Options {
            Lane.Options(
                maxItems: config.batch.maxItems, maxBytes: config.batch.maxBytes, maxBuffer: maxBuffer, interval: config.batch.interval)
        }

        logs = lane("logs", "logs", gathered(maxBuffer: 2_500_000), wrap: list) { config.post("/v1/logs", $0) }
        events = lane("events", "events", gathered(maxBuffer: 1_500_000), wrap: list) { config.post("/v1/events", $0) }
        // one envelope per request, and right away: the error may be the last thing the app does
        errors = lane(
            "errors", "errors", Lane.Options(maxItems: 1, maxBuffer: 1_000_000, interval: 0, atOnce: Lane.errorsAtOnce),
            wrap: { $0.first ?? "" },
            request: config.envelope)
    }

    private static func refused(_ label: String, status: Int, code: String, _ guardian: Guard) {
        if label == "logs" && status == 403 {
            guardian.warn(
                "refused:logs:403", "logs: the project does not accept logs from mobile (\(code)). Allow them in the project settings.")
            return
        }
        guardian.warn("refused:\(label):\(status)", "\(label): rejected (\(status) \(code)).")
    }

    /// Sends what was left from the previous launch.
    func start() {
        for lane in all { lane.start() }
    }

    func lane(_ kind: FitaItem.Kind) -> Lane {
        switch kind {
        case .log: return logs
        case .event: return events
        case .error: return errors
        }
    }

    /// Sends what is in the queues and waits, for up to `timeout`. `true` if all three emptied.
    func flush(timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let group = DispatchGroup()
            let emptied = Locked(true)
            for lane in all {
                group.enter()
                lane.flush(timeout: timeout) { ok in
                    emptied.withLock { $0 = $0 && ok }
                    group.leave()
                }
            }
            group.notify(queue: .global(qos: .utility)) { continuation.resume(returning: emptied.withLock { $0 }) }
        }
    }

    /// Writes to disk what is in memory, without sending.
    func persist() {
        for lane in all { lane.persist() }
    }

    func close() {
        for lane in all { lane.close() }
    }

    /// Waits for the queues to finish what they have already received.
    func sync() {
        for lane in all { lane.sync() }
    }
}
