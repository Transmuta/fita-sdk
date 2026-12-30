import Foundation

/// How logs and events are gathered before a request (the `batch` option of `Fita.start`): it goes on whichever comes
/// first. An error always goes right away, alone.
public struct FitaBatch: Sendable, Equatable {
    /// How long an item waits for others, in seconds: from 0.1 to 60.
    public var interval: TimeInterval
    /// The maximum number of items in a request: up to 100.
    public var maxItems: Int
    /// The maximum number of bytes in a request: from 1 KB to 60 KB, because a request with the public key takes 64 KB.
    public var maxBytes: Int

    /// Without any argument, the default: 1 s, 100 items or 60 KB.
    public init(interval: TimeInterval = 1, maxItems: Int = 100, maxBytes: Int = 60 * 1024) {
        self.interval = interval
        self.maxItems = maxItems
        self.maxBytes = maxBytes
    }

    /// Within the limits, with a warning for each value that was not.
    func checked(_ warn: (_ topic: String, _ message: String) -> Void) -> FitaBatch {
        func pick<T: Comparable>(_ name: String, _ value: T, _ min: T, _ max: T, _ standard: T) -> T {
            // `NaN` is equal to nothing, not even to itself
            let kept = value == value ? Swift.min(max, Swift.max(min, value)) : standard
            if kept != value { warn("batch:\(name)", "batch.\(name) goes from \(min) to \(max): using \(kept).") }
            return kept
        }
        let standard = FitaBatch()
        return FitaBatch(
            interval: pick("interval", interval, 0.1, 60, standard.interval),
            maxItems: pick("maxItems", maxItems, 1, standard.maxItems, standard.maxItems),
            maxBytes: pick("maxBytes", maxBytes, 1024, standard.maxBytes, standard.maxBytes)
        )
    }
}
