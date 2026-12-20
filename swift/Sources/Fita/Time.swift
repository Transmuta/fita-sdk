import Foundation

/// A date in ISO 8601 with milliseconds and the `Z`, like JS's `toISOString`. `nil` for one that does not exist
/// there (infinite, `NaN` or beyond 270 thousand years): turning it into an integer would take the app down.
func isoDate(_ date: Date) -> String? {
    let exact = (date.timeIntervalSince1970 * 1000).rounded(.down)
    guard abs(exact) <= 8.64e15 else { return nil }
    let (seconds, millis) = Int64(exact).flooredDivision(by: 1000)
    var time = time_t(seconds)
    var parts = tm()
    gmtime_r(&time, &parts)
    func pad(_ value: Int, _ width: Int) -> String {
        let text = String(value)
        return String(repeating: "0", count: max(0, width - text.count)) + text
    }
    let day = "\(pad(Int(parts.tm_year) + 1900, 4))-\(pad(Int(parts.tm_mon) + 1, 2))-\(pad(Int(parts.tm_mday), 2))"
    let hour = "\(pad(Int(parts.tm_hour), 2)):\(pad(Int(parts.tm_min), 2)):\(pad(Int(parts.tm_sec), 2))"
    return "\(day)T\(hour).\(pad(Int(millis), 3))Z"
}

extension Int64 {
    /// The division that rounds down: before 1970, the millisecond is still positive.
    fileprivate func flooredDivision(by divisor: Int64) -> (quotient: Int64, remainder: Int64) {
        let (quotient, remainder) = quotientAndRemainder(dividingBy: divisor)
        return remainder < 0 ? (quotient - 1, remainder + divisor) : (quotient, remainder)
    }
}

extension TimeInterval {
    /// A timeout that came from the app, safe for `DispatchTime`: negative or `NaN` is now, and above a year
    /// (infinity too) is a year. Added as it came, it overflows the integer of nanoseconds.
    var safeDelay: TimeInterval {
        self > 0 ? Swift.min(self, 365 * 24 * 60 * 60) : 0
    }
}
