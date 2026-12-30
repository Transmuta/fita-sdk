import Foundation

/// The send queues (logs, events and errors), each one with its own folder, cap and address. Together, they keep up to
/// 5 MB on the device, the session recording included, which only gets what the others leave; the one of the device traces
/// has its own 512 KB on top.
struct Lanes {
    let logs: Lane
    let events: Lane
    let errors: Lane

    let spans: LateLane
    /// The chunks of the session recording, each a request of its own.
    let replays: LateLane
    /// The recording is to wait on the device until there is Wi-Fi.
    let replaysOnWifi = Locked(false)
    /// The processor the recording's sending takes.
    let replaysMeter = Meter()

    /// The ones the app waits for. A recording is in no hurry: what is left of it goes the next time.
    private var all: [Lane] { [logs, errors, events] + (spans.opened.map { [$0] } ?? []) }
    private var every: [Lane] { all + (replays.opened.map { [$0] } ?? []) }

    private static let maxBuffer = 5_000_000
    private static let maxReplays = 1_000_000
    /// At most 20 chunks of the recording a minute, from what was kept offline (`contract/device_replay.json`).
    private static let replaysGap: TimeInterval = 3
    /// What the system's own threads take to send, which nobody here can measure: for each request, and for each KB.
    private static let sending = (request: 5.0, kilobyte: 0.05)

    /// `os`: the system's name, for the traces.
    init(
        config: Config, transport: Transport, guardian: Guard, now: @escaping @Sendable () -> Date, os: String,
        onWifi: @escaping @Sendable () -> Bool
    ) {
        let folder = config.directory.appendingPathComponent("queue", isDirectory: true)
        @Sendable func lane(
            _ name: String, _ label: String, _ options: Lane.Options, wrap: @escaping ([String]) -> String,
            request: @escaping (String) -> Outgoing, refused: @escaping (Int, String) -> Void = { _, _ in }
        ) -> Lane {
            Lane(
                name: name, options: options, directory: folder.appendingPathComponent(name), wrap: wrap,
                send: { body, done in transport.send(request(body), completion: done) },
                onRefused: { status, code in
                    Lanes.refused(label, status: status, code: code, guardian)
                    refused(status, code)
                },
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
        let gather = Lane.Options(
            maxItems: config.batch.maxItems, maxBytes: config.batch.maxBytes, maxBuffer: Tracing.maxBuffer,
            interval: max(config.batch.interval, Tracing.interval))
        spans = LateLane(folder: folder.appendingPathComponent("spans")) { off in
            lane(
                "spans", "traces", gather, wrap: { DeviceSpan.body($0, config, os: os) }, request: { config.post("/v1/traces", $0) },
                refused: { status, _ in if status == 403 { off() } })
        }
        let first = [logs, events, errors]
        let meter = replaysMeter
        let waitsForWifi = replaysOnWifi
        let chunks = Lane.Options(
            maxItems: 1, maxBytes: 1_000_000, maxBuffer: Lanes.maxReplays, interval: 0, gap: Lanes.replaysGap,
            room: { max(0, Lanes.maxBuffer - first.reduce(0) { $0 + $1.bytes }) }, meter: meter)
        replays = LateLane(folder: folder.appendingPathComponent("replay")) { off in
            Lane(
                name: "replay", options: chunks, directory: folder.appendingPathComponent("replay"), wrap: { $0.first ?? "" },
                send: { body, done in
                    if waitsForWifi.withLock({ $0 }), !onWifi() { return done(.retry(after: nil)) }
                    let request = config.recording(body)
                    meter.add(Lanes.sending.request + Lanes.sending.kilobyte * Double(request.body.count) / 1024)
                    transport.send(request, completion: done)
                },
                onRefused: { status, code in if Lanes.isOver(status, code, guardian) { off() } },
                // the oldest pictures give way: nothing the app would want to hear about
                now: now)
        }
    }

    /// Whether this answer ends the recording (`answers` in `contract/device_replay.json`). A chunk that was wrong, too big
    /// or of a screen that is not recorded is only thrown away.
    private static func isOver(_ status: Int, _ code: String, _ guardian: Guard) -> Bool {
        if status == 400 || status == 413 || code == "replay_page_off" { return false }
        if code != "replay_off" {
            guardian.warn(
                "refused:replay:\(status)",
                "the session recording was rejected (\(status) \(code)), and stops until the app opens again.")
        }
        return true
    }

    private static func refused(_ label: String, status: Int, code: String, _ guardian: Guard) {
        if label == "logs" && status == 403 {
            guardian.warn(
                "refused:logs:403", "logs: the project does not accept logs from mobile (\(code)). Allow them in the project settings.")
            return
        }
        // turned off in the project: nothing to warn about
        if label == "traces" && status == 403 && code == "public_key" { return }
        guardian.warn("refused:\(label):\(status)", "\(label): rejected (\(status) \(code)).")
    }

    /// Sends what was left from the previous launch.
    func start() {
        for lane in all { lane.start() }
    }

    /// `nil`: the one of the traces, while they are off.
    func lane(_ kind: FitaItem.Kind) -> Lane? {
        switch kind {
        case .log: return logs
        case .event: return events
        case .error: return errors
        case .span: return spans.opened
        }
    }

    /// Sends what is in the queues and waits, for up to `timeout`. `true` if they all emptied.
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
        for lane in every { lane.persist() }
    }

    func close() {
        for lane in every { lane.close() }
    }

    /// Waits for the queues to finish what they have already received.
    func sync() {
        for lane in every { lane.sync() }
    }
}
