import Fita
import Foundation

/// What Fita wants recorded (`settings` and `screens` in `contract/device_replay.json`). What cannot be read counts as off.
struct Wanted: Sendable {
    let sampleRate: Double
    let onError: Double
    let wifiOnly: Bool
    private let screens: [ScreenPattern]
    private let ignored: [ScreenPattern]

    /// `nil`: nothing is to be recorded.
    init?(_ replay: JSON) {
        guard replay["enabled"]?.bool == true else { return nil }
        let rate = { (name: String) -> Double in
            let rate = replay[name]?.number ?? 0
            return (0...1).contains(rate) ? rate : 0
        }
        let patterns = { (name: String) in ScreenPattern.all(replay[name]?.array?.compactMap(\.string) ?? []) }
        sampleRate = rate("sample_rate")
        onError = rate("on_error")
        wifiOnly = replay["wifi_only"]?.bool == true
        screens = patterns("screens")
        ignored = patterns("ignore_screens")
        if sampleRate == 0, onError == 0 { return nil }
    }

    /// Is this screen one to record? The ones never to record win.
    func has(_ screen: String) -> Bool {
        !ignored.contains { $0.matches(screen) } && (screens.isEmpty || screens.contains { $0.matches(screen) })
    }
}

/// The name of a screen, or of several: `*` is any stretch, slashes too.
struct ScreenPattern: Sendable {
    private let pieces: [String]

    static func all(_ names: [String]) -> [ScreenPattern] {
        names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.map { name in
            ScreenPattern(pieces: name.split(separator: "*", omittingEmptySubsequences: false).map(String.init))
        }
    }

    func matches(_ screen: String) -> Bool {
        guard let first = pieces.first, let last = pieces.last, pieces.count > 1 else { return screen == pieces.first }
        guard screen.hasPrefix(first), screen.hasSuffix(last), screen.count >= first.count + last.count else { return false }
        // each one in the middle, as early as it goes
        var rest = screen.dropFirst(first.count).dropLast(last.count)
        for piece in pieces.dropFirst().dropLast() where !piece.isEmpty {
            guard let found = rest.range(of: piece) else { return false }
            rest = rest[found.upperBound...]
        }
        return true
    }
}
