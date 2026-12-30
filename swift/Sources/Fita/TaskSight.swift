/// The states of a `URLSessionTask`.
enum TaskState {
    case running, suspended, canceling, completed
}

/// What the hook on `resume` decides (`NetworkHook`), apart from Objective-C.
enum TaskSight {
    /// Is a task that is about to resume, and that nobody follows yet, a request that begins now? One that already moved
    /// some bytes began before the hook was there: how long it took is not known.
    static func begins(isTransfer: Bool, state: TaskState?, bytesMoved: Int64) -> Bool {
        isTransfer && state == .suspended && bytesMoved == 0
    }

    /// In a chain of classes, from the concrete one up, the ones with a method of their own, by the implementation each
    /// one answers with (`nil`, it has none). Swapping an inherited one would change the class above, and twice.
    static func owners<T: Equatable>(_ chain: [T?]) -> [Int] {
        chain.indices.filter { chain[$0] != nil && ($0 + 1 == chain.count || chain[$0] != chain[$0 + 1]) }
    }
}
