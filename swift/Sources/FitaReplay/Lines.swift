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
