/// The keypads an app draws by itself (for a PIN, for an amount). Where the finger goes down on one tells what was typed, so
/// a touch there does not go, and the keys are all of the same grey, also the one being pressed.
enum Keypads {
    /// Something that can be touched, and may be a key.
    struct Key: Sendable {
        let area: Area
        let label: Label
    }

    enum Label: Sendable {
        /// Its text is a single character.
        case one
        /// It has no text at all: a drawing, maybe of a digit.
        case none
        /// It has a text, which is no key.
        case more

        /// What a key with this text is. Like the ones of a phone, `2` with `ABC` below counts as a single one.
        init(_ text: String?) {
            let words = (text ?? "").split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            guard let first = words.first else {
                self = .none
                return
            }
            self = first.count == 1 && words.dropFirst().reduce(0, { $0 + $1.count }) <= 4 ? .one : .more
        }
    }

    private static let enough = 6
    private static let grid = 9

    /// The places of the keypads among `keys`.
    static func find(_ keys: [Key]) -> [Area] {
        var found: [Area] = []
        let ones = keys.filter { $0.label == .one }
        // no single character is touched without being hidden, even one alone
        if ones.count < enough { found += ones.map(\.area) } else { found.append(around(ones, keys)) }
        let drawn = keys.filter { $0.label != .more }
        for key in drawn {
            let same = drawn.filter { isLike(key.area, $0.area) }
            if same.count >= grid, isGrid(same) {
                found.append(around(same, keys))
                break
            }
        }
        return found
    }

    /// With the delete and the confirm keys, which are beside the others and have no digit.
    private static func around(_ pad: [Key], _ all: [Key]) -> Area {
        let key = pad[0].area
        let whole = pad.reduce(key) { $0.with($1.area) }
        let reach = whole.wider(by: min(key.width, key.height) / 2)
        return all.filter { $0.area.touches(reach) && $0.area.height <= key.height * 2 && $0.area.width <= key.width * 3 }
            .reduce(whole) { $0.with($1.area) }
    }

    private static func isLike(_ a: Area, _ b: Area) -> Bool {
        abs(a.width - b.width) * 6 <= a.width && abs(a.height - b.height) * 6 <= a.height
    }

    /// At least three rows and three columns.
    private static func isGrid(_ keys: [Key]) -> Bool {
        let columns = places(keys.map(\.area.left), near: keys[0].area.width / 2)
        let rows = places(keys.map(\.area.top), near: keys[0].area.height / 2)
        return (3...6).contains(columns) && rows >= 3 && columns * rows <= keys.count * 2
    }

    private static func places(_ sides: [Int], near: Int) -> Int {
        sides.reduce(into: [Int]()) { places, side in
            if !places.contains(where: { abs($0 - side) <= near }) { places.append(side) }
        }.count
    }
}
