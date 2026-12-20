#if canImport(ObjectiveC)
import Foundation

/// The Objective-C exception nobody handled (`NSInvalidArgumentException`, an index out of bounds in an
/// `NSArray`…): recorded with the stack of where it was raised, before the app dies. The hook of whoever was
/// already there (another crash SDK) is still called, after ours.
enum ExceptionHook {
    private nonisolated(unsafe) static var previous: (@convention(c) (NSException) -> Void)?
    private nonisolated(unsafe) static weak var client: Client?
    private nonisolated(unsafe) static var installed = false
    private static let lock = NSLock()

    static func install(_ target: Client) {
        lock.lock()
        defer { lock.unlock() }
        client = target
        guard !installed else { return }
        installed = true
        previous = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { exception in
            ExceptionHook.client?.recordUncaught(
                type: exception.name.rawValue,
                value: exception.reason ?? "",
                addresses: exception.callStackReturnAddresses.map { $0.uintValue }
            )
            ExceptionHook.previous?(exception)
        }
    }
}
#endif
