/// How wide the block of a line of text is. The real width would tell how many characters a short secret has (a code, the
/// end of a card), so it grows in steps of several characters: from one character to seven or so, the block is the same.
enum Lines {
    enum Side: Sendable {
        case left, middle, right
    }

    /// The step, in heights of the line. A digit takes a little under half of one.
    private static let step = 3.5
    /// How much of the line's height the block takes.
    private static let fill = 0.62

    /// More than any screen shows.
    private static let most = 4000

    /// How wide a text is about to be, and in how many lines, when it has `width` to be in: by its characters. What draws
    /// text is not asked, for it makes the main thread wait when another one is using it, and the block is in steps anyway.
    static func guess(_ words: String, size: Double, in width: Double) -> (width: Double, lines: Int) {
        guard size > 0, width > 0 else { return (0, 0) }
        var widest = 0.0
        var lines = 0
        for line in words.unicodeScalars.prefix(most).split(separator: "\n", omittingEmptySubsequences: false) {
            let long = line.reduce(0) { $0 + part($1) } * size
            widest = max(widest, long)
            lines += max(1, Int((long / width).rounded(.up)))
        }
        return (min(widest, width), lines)
    }

    /// Of the size of the text. Every digit is the same, as every other letter: what is written is not told.
    private static func part(_ scalar: Unicode.Scalar) -> Double {
        switch scalar.value {
        case 0x20: 0.28
        // Chinese, Japanese, Korean and the emoji are square
        case 0x1100...: 1
        default: 0.55
        }
    }

    /// The block of the line that is at `line`, inside `limit`. The side that stays is the one the text starts at.
    static func block(_ line: Area, _ side: Side, in limit: Area) -> Area {
        let step = max(1, Int((Double(line.height) * Lines.step).rounded()))
        let width = (max(line.width, 1) + step - 1) / step * step
        let from: Int
        switch side {
        case .left: from = line.left
        case .middle: from = (line.left + line.right - width) / 2
        case .right: from = line.right - width
        }
        let cut = Int((Double(line.height) * (1 - fill) / 2).rounded())
        return Area(from, line.top + cut, from + width, line.bottom - cut).cut(to: limit)
    }
}
