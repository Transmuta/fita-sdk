/// Where a statement ends is not always certain, so a text has many readings, each one of the text as it came, and what any
/// of them hides is hidden (`readings_about`, in `contract/driver_text.json`).
enum Readings {
    /// What one reading left of a text: the one that came, or one as long as it, where some words are blank.
    struct One {
        let of: Bytes
        let left: Bytes
    }

    /// What any of the readings hides. `read` is told whether the text is the one that came.
    static func hideAny(_ text: Bytes, _ read: (Bytes, Bool) -> [One]) -> Bytes {
        if let spans = spans(read(text, true)) { return cut(text, spans) }
        // the log of a query goes out without its colours. One inside another leaves a new one: taking them out one by one
        // could take forever
        guard let plain = Colors.strip(text), Colors.strip(plain) == nil, let spans = spans(read(plain, false)) else {
            return Bytes(Bytes.redacted)
        }
        return cut(plain, spans)
    }

    /// What the readings hide, or `nil` when one of them left another text.
    private static func spans(_ readings: [One]) -> [Range<Int>]? {
        var all: [Range<Int>] = []
        for one in readings {
            guard let found = spans(one.of, one.left) else { return nil }
            all += found
        }
        return all
    }

    /// The text with `x` in the place of each byte that is not in the other, or `nil` when nothing was hidden in it.
    static func blankHidden(_ text: Bytes, _ hidden: Bytes) -> Bytes? {
        // the marks that were already in it are not pieces
        guard text.bytes != hidden.bytes, let spans = spans(text, hidden) else { return nil }
        var bytes = text.bytes
        for span in spans { for i in span { bytes[i] = 0x78 } }
        return Bytes(bytes)
    }

    /// The text with `x` in the place of each backslash right before a single quote, or `nil` when it has none.
    static func blankEscapes(_ text: Bytes) -> Bytes? {
        guard var at = text.find(escape, from: 0) else { return nil }
        var bytes = text.bytes
        while true {
            bytes[at] = 0x78
            guard let next = text.find(escape, from: at + 1) else { return Bytes(bytes) }
            at = next
        }
    }

    private static let escape = Array("\\'".utf8)

    /// Which pieces of a text are not in the other, where each one became the mark.
    static func spans(_ text: Bytes, _ hidden: Bytes) -> [Range<Int>]? {
        guard var mark = hidden.find(Bytes.redacted, from: 0) else { return text.bytes == hidden.bytes ? [] : nil }
        guard text.has(Array(hidden.bytes[0..<mark]), at: 0) else { return nil }
        var spans: [Range<Int>] = []
        var at = mark
        while true {
            let from = mark + Bytes.redacted.count
            guard let next = hidden.find(Bytes.redacted, from: from) else {
                let end = text.count - (hidden.count - from)
                guard end >= at, text.has(Array(hidden.bytes[from...]), at: end) else { return nil }
                return spans + [at..<end]
            }
            let piece = Array(hidden.bytes[from..<next])
            guard let found = piece.isEmpty ? at : text.find(piece, from: at) else { return nil }
            spans.append(at..<found)
            at = found + piece.count
            mark = next
        }
    }

    /// The text with the mark in the place of the spans, one for the ones that touch.
    private static func cut(_ text: Bytes, _ spans: [Range<Int>]) -> Bytes {
        var joined: [Range<Int>] = []
        for span in spans.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = joined.last, span.lowerBound <= last.upperBound {
                joined[joined.count - 1] = last.lowerBound..<max(last.upperBound, span.upperBound)
            } else {
                joined.append(span)
            }
        }
        return text.hiding(joined)
    }
}
