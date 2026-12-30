import Foundation

/// A queue that opens only after Fita says to send what goes in it (the device traces and the session recording), apart
/// from the others, so that it never takes the place of an error. Until then, neither its folder is created nor what was
/// left from the last launch goes.
final class LateLane: Sendable {
    private let lane = Locked<Lane?>(nil)
    private let folder: URL
    private let make: @Sendable (_ off: @escaping @Sendable () -> Void) -> Lane
    private let listener = Locked<(@Sendable () -> Void)?>(nil)

    /// `make` receives what to call when the project does not take what is in it.
    init(folder: URL, make: @escaping @Sendable (_ off: @escaping @Sendable () -> Void) -> Lane) {
        self.folder = folder
        self.make = make
    }

    /// Hears that the project does not take it.
    func onOff(_ off: @escaping @Sendable () -> Void) {
        listener.withLock { $0 = off }
    }

    /// `nil` until it opens.
    var opened: Lane? { lane.withLock { $0 } }

    /// Sends what was left from the last launch, and takes the new ones.
    func open() {
        if opened != nil { return }
        let new = make { [weak self] in self?.listener.withLock { $0 }?() }
        lane.withLock { $0 = new }
        new.start()
    }

    /// Throws away what was not sent, from the device too: it is off, or the consent was withdrawn.
    func clear() {
        if let opened { opened.clear() } else { try? FileManager.default.removeItem(at: folder) }
    }
}
