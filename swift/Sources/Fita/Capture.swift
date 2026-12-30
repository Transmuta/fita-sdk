import Foundation

/// The errors: what the app handled, the app hang and the crash from the previous launch, with who the user was
/// and the variants they were seeing.
struct Capture {
    let config: Config
    let device: Device
    let scope: Locked<Scope>
    let disk: Disk
    let outbox: Outbox
    /// `nil` with `captureCrashes` off.
    let crash: CrashStore?
    let now: @Sendable () -> Date
    /// Hears each error on its way to Fita, as it goes.
    private let failed: @Sendable (JSON) -> Void
    /// The process's images, read on the first error: reading all of them costs, and they hardly change.
    private let images = Locked<[ErrorReport.Image]?>(nil)

    init(
        config: Config, device: Device, scope: Locked<Scope>, disk: Disk, outbox: Outbox, crash: CrashStore?,
        now: @escaping @Sendable () -> Date, failed: @escaping @Sendable (JSON) -> Void
    ) {
        self.config = config
        self.device = device
        self.scope = scope
        self.disk = disk
        self.outbox = outbox
        self.crash = crash
        self.now = now
        self.failed = failed
    }

    /// The handled error, with the causes and the stack of where it was called. The id, or `nil` if
    /// `ignoreErrors` or `beforeSend` held it.
    func error(_ error: Error?, _ fields: [String: Any]?, stack: [UInt]) -> String? {
        let images = loadedImages()
        let values = ErrorReport.values(error, addresses: stack, images: images, handled: true, mechanism: "generic")
        var extra = fields.map(JSON.from) ?? .object([])
        // a field of the app's with the same name wins
        for (name, value) in error.map(ErrorReport.allDetails) ?? [] where extra[name] == nil { extra = extra.setting(name, value) }
        return put(values, extra: extra, images: images, stack: stack)
    }

    /// The app stuck for more than 2 s, which the watchdog saw.
    func hang(duration: TimeInterval, stack: [UInt]) {
        let images = loadedImages()
        let value = ErrorReport.decorate(
            .object([("type", .string("AppHang")), ("value", .string("the app hung for more than 2 s"))]),
            addresses: stack, images: images, handled: true, mechanism: "app_hang"
        )
        _ = put([value], extra: .object([("duration_ms", .int(Int64(duration * 1000)))]), images: images, stack: stack)
    }

    private func loadedImages() -> [ErrorReport.Image] {
        if let cached = images.withLock({ $0 }) { return cached }
        // outside the lock: dyld has its own, and whoever is loading a framework now may be calling Fita
        let all = ErrorReport.loadedImages()
        images.withLock { $0 = all }
        return all
    }

    private func put(_ values: [JSON], extra: JSON, images: [ErrorReport.Image], stack: [UInt]) -> String? {
        if config.ignored.match(values) { return nil }
        let id = ErrorReport.eventId()
        let event = ErrorReport.event(
            id: id, time: now().timeIntervalSince1970, level: "error", values: values,
            scope: scope.withLock { $0.report(config, device) }, extra: extra, sdk: Client.sdk, images: images, stack: stack
        )
        var sent: JSON?
        let isKept = outbox.put(.error, event, priority: 3) { ready in
            sent = ready
            return envelope(ready, id: id)
        }
        if let sent { failed(sent) }
        return isKept ? id : nil
    }

    private func envelope(_ ready: JSON, id: String) -> String {
        // `beforeSend` may have removed or changed the id: the envelope's is the event's
        let id = ready["event_id"]?.string ?? id
        return ErrorReport.envelope(ready.setting("event_id", .string(id)), eventId: id, sdk: Client.sdk, now: now())
    }

    // MARK: - The crash

    /// Sends the crash from the previous launch, with the user and the version from that time, and only returns with
    /// it in the device's queue. Its record is removed after that: if the app closes in the middle, the next launch
    /// finds it again, and, if it is already in the queue, does not put it there a second time.
    ///
    /// `false` if it could not be written (the disk is full): it goes from memory, if there is time, and the record
    /// stays where it is. It may be sent twice, with the same id, and it is not lost.
    func sendPreviousCrash() -> Bool {
        guard let crash, let id = crash.pendingId() else { return true }
        if crash.beginAttempt(), !outbox.lanes.errors.contains(id), let event = crash.event(id: id, sdk: Client.sdk, now: now()),
            !config.ignored.match(event["exception"]?["values"]?.array)
        {
            guard outbox.store(.error, event, priority: 3, body: { envelope($0, id: id) }) else { return false }
        }
        crash.discard()
        return true
    }

    /// Who the user is, the variants and the device now: what the crash carries on the next launch.
    func saveScope() {
        guard let crash else { return }
        let report = config.redact.clean(scope.withLock { $0.report(config, device) })
        disk.async { crash.saveScope(report) }
    }
}
