import Foundation

/// A value behind a lock, read and changed only inside `withLock`.
///
/// The standard library's `Mutex` only exists from iOS 18 on. The lock is not reentrant: only work in memory goes
/// inside the block, never the app's code (`beforeSend`, the `description` of an object of its own), disk or
/// network. The app's code can call Fita back, or wait for another thread that calls it, and the app would stop
/// forever.
package final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    package init(_ value: Value) {
        self.value = value
    }

    package func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
