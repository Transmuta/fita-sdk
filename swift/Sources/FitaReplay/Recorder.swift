import Fita

/// One visit being recorded, cut into chunks (`contract/device_replay.json`). It decides once per visit: all of it goes, or
/// it waits in memory, the last minute only, for an error, or nothing is kept at all.
///
/// Whoever calls holds no thread for long: the pictures arrive ready. All of it is under one lock.
final class Recorder: Sendable {
    static let chunk: Int64 = 10_000

    /// What to do with the visit.
    enum Mode: String, Sendable {
        case all
        case onError = "on_error"
        case none
    }

    /// What the main thread asks, many times a second: it does not wait there for a chunk being made. `frame` and `touch`
    /// look again.
    fileprivate struct Glance {
        var isRecording = false
        var isOpened = false
        var from = Int64.max
        var until = Int64.min
    }

    private let state: Locked<Recording>
    private let glance = Locked(Glance())

    /// `alarm`: asks for `tick` in so many ms, by whoever has a thread for it. `ignored`: the screens the app never records.
    init(_ link: any ReplayLink, ignored: [ScreenPattern], alarm: @escaping @Sendable (Int64) -> Void) {
        state = Locked(Recording(link: link, ignored: ignored, alarm: alarm))
    }

    private func change(_ body: (inout Recording) -> Void) {
        state.withLock { recording in
            body(&recording)
            let now = recording.glance
            glance.withLock { $0 = now }
        }
    }

    /// The visit may be another, or nothing may be recorded anymore, without a visitor. `draw`: from 0 to 1, once per visit.
    func visit(_ visitor: String?, session: String, startedAt: Int64, wanted: JSON, draw: Double) {
        change { $0.visit(visitor, session, startedAt, wanted, draw) }
    }

    /// The recording ends here for this visit: it was too much for the device.
    func stop() { change { $0.stop() } }

    /// Is this visit being recorded, on whatever screen?
    var isRecording: Bool { glance.withLock { $0.isRecording } }

    /// Is a picture of the screen of any use now?
    func isOn(_ now: Int64) -> Bool { glance.withLock { now >= $0.from && now < $0.until } }

    /// Is there no picture yet of this screen? Then one goes even if it is like the last one.
    var isBlank: Bool { glance.withLock { !$0.isOpened } }

    /// The screen in front.
    func screen(_ path: String, _ now: Int64) { change { $0.screen(path, now) } }

    /// One more picture, as a `data:` address, of a screen with this size in points.
    func frame(_ picture: String, _ width: Int, _ height: Int, _ at: Int64) {
        change { $0.frame(picture, width, height, at) }
    }

    /// The finger came down here and up again.
    func touch(_ place: Place, _ at: Int64) { change { $0.touch(place, at) } }

    /// An error is on its way to Fita: it closes the chunk, and what waited for one goes.
    func error(_ message: String, where place: String, _ at: Int64) {
        change { $0.error(message, place, at) }
    }

    /// Closes the chunk that is past its time.
    func tick(_ now: Int64) { change { $0.tick(now) } }

    /// What there is goes to the queue.
    func close() { change { $0.close() } }

    /// How many chunks wait for an error. Only the tests ask.
    var waiting: Int { state.withLock { $0.held.count } }
}

/// What the lock of `Recorder` guards.
private struct Recording {
    private static let chunkBytes = 128 * 1024
    private static let maxFrames = 60
    private static let maxNumber = 1999
    private static let visit: Int64 = 60 * 60_000
    /// Fita takes 30.
    private static let perMinute = 28
    private static let heldFor: Int64 = 60_000
    private static let heldBytes = 1024 * 1024
    /// A picture this close to a screen that is never recorded may already be of it.
    private static let near: Int64 = 1000
    private static let rage = 30
    private static let maxEarly = 20

    struct Chunk {
        let view: Int
        let path: String
        let began: Int64
        var events: [Event] = []
        var bytes = 0
        var frames = 0
        var saysScreen = false

        var ended: Int64 { events.last?.at ?? began }
    }

    private let link: any ReplayLink
    private let ignored: [ScreenPattern]
    private let alarm: @Sendable (Int64) -> Void

    private var mode = Recorder.Mode.none
    private var wanted: Wanted?
    private var visitor = ""
    private var session: String?
    private var startedAt: Int64 = 0
    private var seq = 0
    private var view = -1
    private var path = ""
    private var isRecorded = false
    /// The picture of a screen that is never recorded may still be on its way out.
    private var notBefore: Int64 = 0
    private var open: Chunk?
    /// Did this view have its first chunk?
    private var isOpened = false
    /// The last one, for a chunk that has to begin with it.
    private var picture: String?
    private var width = 0
    private var height = 0
    private(set) var held: [Chunk] = []
    /// When the last chunks left.
    private var sent: [Int64] = []
    private var early: [Event] = []
    private var touches: [(at: Int64, place: Place)] = []

    init(link: any ReplayLink, ignored: [ScreenPattern], alarm: @escaping @Sendable (Int64) -> Void) {
        self.link = link
        self.ignored = ignored
        self.alarm = alarm
    }

    // MARK: - The visit

    mutating func visit(_ next: String?, _ nextSession: String, _ started: Int64, _ replay: JSON, _ draw: Double) {
        guard let next else {
            forget()
            session = nil
            return
        }
        // a change in Fita is for the next visit
        if nextSession == session { return }
        close()
        forget()
        visitor = next
        session = nextSession
        startedAt = started
        seq = 0
        view = -1
        wanted = Wanted(replay)
        guard let wanted else { return }
        if let last = link.saved(), last["session"]?.string == nextSession {
            seq = Recording.count(last["seq"])
            view = Recording.count(last["view"])
            mode = Recorder.Mode(rawValue: last["mode"]?.string ?? "") ?? .none
        } else {
            mode = Recording.draw(draw, wanted)
        }
        save()
        if mode != .none { link.open(wifiOnly: wanted.wifiOnly) }
        if !path.isEmpty { enter() }
    }

    private static func count(_ value: JSON?) -> Int {
        Int(min(Double(maxNumber + 1), max(0, value?.number ?? 0)))
    }

    private static func draw(_ draw: Double, _ wanted: Wanted) -> Recorder.Mode {
        if draw < wanted.sampleRate { return .all }
        // among the ones that were not drawn
        return wanted.onError >= 1 || (draw - wanted.sampleRate) / (1 - wanted.sampleRate) < wanted.onError ? .onError : .none
    }

    private func save() {
        guard let session else { return }
        link.save(["session": .string(session), "seq": .int(Int64(seq)), "view": .int(Int64(view)), "mode": .string(mode.rawValue)])
    }

    /// Nothing of the visit stays.
    private mutating func forget() {
        mode = .none
        open = nil
        isOpened = false
        picture = nil
        held = []
        early = []
        touches = []
    }

    mutating func stop() {
        close()
        forget()
        save()
    }

    var glance: Recorder.Glance {
        let isRecording = mode != .none
        guard isRecording, isRecorded, seq <= Recording.maxNumber, view <= Recording.maxNumber else {
            return .init(isRecording: isRecording, isOpened: isOpened)
        }
        return .init(isRecording: true, isOpened: isOpened, from: notBefore, until: startedAt + Recording.visit)
    }

    private func isOn(_ now: Int64) -> Bool {
        let glance = glance
        return now >= glance.from && now < glance.until
    }

    // MARK: - The screen

    mutating func screen(_ next: String, _ now: Int64) {
        if next.isEmpty || next == path { return }
        let was = path.isEmpty || isRecorded
        path = next
        let will = mode != .none && isAllowed
        if was, !will { trim(after: now - Recording.near) }
        close()
        if !was, will { notBefore = now + Recording.near }
        enter()
    }

    private mutating func enter() {
        if mode == .none { return }
        view += 1
        isRecorded = isAllowed
        isOpened = false
        picture = nil
        early = []
        touches = []
    }

    private var isAllowed: Bool { wanted?.has(path) == true && !ignored.contains { $0.matches(path) } }

    /// What happened after that was already of the next screen.
    private mutating func trim(after moment: Int64) {
        guard var chunk = open else { return }
        chunk.events.removeAll { $0.at > moment }
        // without the page there is nothing to swap the picture of
        open = chunk.events.isEmpty || (chunk.events.count < 3 && !isOpened) ? nil : chunk
    }

    // MARK: - What happens in it

    mutating func frame(_ next: String, _ w: Int, _ h: Int, _ at: Int64) {
        if !isOn(at) { return }
        let isTurned = picture != nil && (w != width || h != height)
        if isTurned {
            close()
            picture = nil
        }
        (width, height) = (w, h)
        var chunk = self.chunk(at)
        let isFirst = !isOpened
        if isFirst || isTurned {
            chunk.events += page(next, at)
            if isFirst {
                chunk.events.append(.screen(at + 2, path))
                chunk.saysScreen = true
                for var event in early {
                    event.at = max(event.at, at + 2)
                    chunk.events.append(event)
                }
                early = []
            }
            isOpened = true
        } else {
            chunk.events.append(.frame(at, next))
        }
        picture = next
        chunk.bytes += next.utf8.count * 3 / 4
        chunk.frames += 1
        open = chunk
        if chunk.bytes >= Recording.chunkBytes || chunk.frames >= Recording.maxFrames { close() }
    }

    private func page(_ picture: String, _ at: Int64) -> [Event] {
        [.size(at, width, height), .snapshot(at + 1, picture)]
    }

    /// The one that is open now. What waits for an error may lose its beginning: there, each chunk begins with the page.
    private mutating func chunk(_ at: Int64) -> Chunk {
        if let open, at - open.began >= Recorder.chunk { close() }
        if let open { return open }
        var new = Chunk(view: view, path: path, began: at)
        alarm(Recorder.chunk)
        if mode == .onError, isOpened, let picture {
            new.events = page(picture, at)
            new.bytes = picture.utf8.count * 3 / 4
        }
        return new
    }

    mutating func tick(_ now: Int64) {
        guard let open else { return }
        let left = open.began + Recorder.chunk - now
        if left <= 0 { close() } else { alarm(left) }
    }

    mutating func touch(_ place: Place, _ at: Int64) {
        if !isOn(at) { return }
        touches.removeAll { at - $0.at > 1000 }
        let near = touches.filter { last in
            let (x, y) = (last.place.x - place.x, last.place.y - place.y)
            return x * x + y * y <= Recording.rage * Recording.rage
        }
        touches.append((at, place))
        happened(.touch(at, place, times: near.count + 1))
    }

    private mutating func happened(_ event: Event) {
        var chunk = isOpened ? self.chunk(event.at) : nil
        // the one before it may have been lost, with the page
        if isOpened {
            chunk?.events.append(event)
            open = chunk
        } else if early.count < Recording.maxEarly {
            early.append(event)
        }
    }

    mutating func error(_ message: String, _ place: String, _ at: Int64) {
        if mode == .none { return }
        if isOn(at) { happened(.error(at, message, where: place)) }
        close()
        if mode != .onError { return }
        mode = .all
        var last = -1
        for var chunk in held {
            // the one that said which screen it is may have been let go
            if chunk.view != last, !chunk.saysScreen { chunk.events.insert(.screen(chunk.began + 2, chunk.path), at: 2) }
            last = chunk.view
            send(chunk)
        }
        held = []
        save()
    }

    // MARK: - What goes

    mutating func close() {
        guard let chunk = open else { return }
        open = nil
        if chunk.events.isEmpty { return }
        if mode == .all {
            send(chunk)
            save()
            return
        }
        held.append(chunk)
        var bytes = held.reduce(0) { $0 + $1.bytes }
        while held.count > 1, chunk.ended - held[0].ended > Recording.heldFor || bytes > Recording.heldBytes {
            bytes -= held.removeFirst().bytes
        }
    }

    private mutating func send(_ chunk: Chunk) {
        sent.removeAll { chunk.ended - $0 > 60_000 }
        guard let session, seq <= Recording.maxNumber, chunk.view <= Recording.maxNumber else { return }
        if sent.count >= Recording.perMinute {
            // it is lost, maybe with the page of its screen: what comes next begins with a new one
            if chunk.view == view { isOpened = false }
            return
        }
        sent.append(chunk.ended)
        link.send([
            "session_id": .string(session), "visitor_id": .string(visitor), "person_id": .string(link.personId),
            "env": .string(link.env), "device": "app", "os": .string(link.os), "seq": .int(Int64(seq)),
            "view": .int(Int64(chunk.view)), "started_at": .int(startedAt), "path": .string(chunk.path),
            "events": .array(chunk.events.map(\.json)),
        ])
        seq += 1
    }
}
