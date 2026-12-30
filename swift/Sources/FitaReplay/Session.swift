import Fita
import Foundation

/// Goes up with each screen and each visit: a picture that took too long is not of the next one.
final class Turn: Sendable {
    private let number = Locked(0)

    var now: Int { number.withLock { $0 } }
    func next() { number.withLock { $0 += 1 } }
}

/// The recording while the app is open: what the SDK says goes to the `Recorder`, in order, and the camera is told when to
/// look again.
final class Session: ReplayListener {
    /// What the camera needs of the platform: `UIKit`, on the main thread.
    struct Camera: Sendable {
        /// Something else is in front: there is a picture to take. From any thread.
        let look: @Sendable () -> Void
        /// Nothing else is recorded.
        let close: @Sendable () -> Void
    }

    let recorder: Recorder
    let turn = Turn()
    let link: any ReplayLink
    /// Where all of the recording runs, except the look at the views.
    let queue: DispatchQueue
    private let inbox: Inbox
    private let camera = Locked<Camera?>(nil)
    private let isClosed = Locked(false)
    private let onClosed: @Sendable (Session) -> Void

    init(_ link: any ReplayLink, ignored: [String], onClosed: @escaping @Sendable (Session) -> Void = { _ in }) {
        let queue = DispatchQueue(label: "sh.fita.replay", qos: .utility, autoreleaseFrequency: .workItem)
        let meter = link.meter
        let itself = Locked<Weak<Recorder>>(Weak())
        recorder = Recorder(link, ignored: ScreenPattern.all(ignored)) { wait in
            queue.asyncAfter(deadline: .now() + .milliseconds(Int(wait))) {
                meter.measure { itself.withLock { $0.object }?.tick(Session.now()) }
            }
        }
        inbox = Inbox { work in queue.async { meter.measure(work) } }
        self.link = link
        self.queue = queue
        self.onClosed = onClosed
        let recorder = recorder
        itself.withLock { $0.object = recorder }
    }

    /// In ms since 1970.
    static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    /// Where the pictures come from.
    func use(_ next: Camera) {
        if isClosed.withLock({ $0 }) { return next.close() }
        camera.withLock { $0 = next }
        next.look()
    }

    /// The weight was too much for this device.
    func tooMuch() {
        recorder.stop()
        link.warn("weight", "the session recording weighed too much on this device, and stopped for this visit.")
    }

    // MARK: - What the SDK says

    func visit(_ visitor: String?, session: String, startedAt: Int64, wanted: JSON) {
        // before the rest: a picture on its way is of the visit that ends
        turn.next()
        let recorder = recorder
        let work: Inbox.Work = {
            recorder.visit(visitor, session: session, startedAt: startedAt, wanted: wanted, draw: Double.random(in: 0..<1))
        }
        if visitor == nil {
            // nothing stays, not even for a while
            inbox.now(work)
        } else {
            inbox.add {
                work()
                self.look()
            }
        }
    }

    func screen(_ path: String) {
        let now = Session.now()
        let recorder = recorder
        // before the rest: a picture on its way is of the screen that goes
        turn.next()
        inbox.add {
            recorder.screen(path, now)
            self.look()
        }
    }

    func error(_ message: String, where place: String, isLast: Bool) {
        let now = Session.now()
        let recorder = recorder
        let work: Inbox.Work = { recorder.error(message, where: place, now) }
        if isLast { finish(work) } else { inbox.add(work) }
    }

    func backgrounded() {
        let recorder = recorder
        finish { recorder.close() }
    }

    func closed() {
        isClosed.withLock { $0 = true }
        backgrounded()
        let camera = camera.withLock { camera in
            defer { camera = nil }
            return camera
        }
        camera?.close()
        onClosed(self)
    }

    private func finish(_ work: @escaping Inbox.Work) {
        inbox.now(work)
        // outside the inbox: the queue that sends may be waiting for its turn there
        link.settle()
    }

    /// Only once the recorder knows of it: before that, the camera would hear that there is nothing to record.
    private func look() {
        camera.withLock { $0 }?.look()
    }
}

private struct Weak<Object: AnyObject & Sendable>: Sendable {
    weak var object: Object?
}
