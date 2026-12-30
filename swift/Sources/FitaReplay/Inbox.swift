import Fita
import Foundation

/// What happened in the app, in order. Most of it waits for the recording's queue; when the app is about to close, whoever
/// says so does all of it at once.
final class Inbox: Sendable {
    typealias Work = @Sendable () -> Void

    private let later: @Sendable (@escaping Work) -> Void
    private let waiting = Locked<[Work]>([])
    private let turn = NSLock()

    init(later: @escaping @Sendable (@escaping Work) -> Void) {
        self.later = later
    }

    func add(_ work: @escaping Work) {
        waiting.withLock { $0.append(work) }
        later { self.empty() }
    }

    /// Does it now, after what came before.
    func now(_ work: @escaping Work) {
        waiting.withLock { $0.append(work) }
        empty()
    }

    private func empty() {
        turn.lock()
        defer { turn.unlock() }
        while let next = waiting.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { next() }
    }
}
