/// A rectangle of the screen, in pixels, with the sides straight: of what is turned, the box around it.
struct Area: Hashable, Sendable {
    var left: Int
    var top: Int
    var right: Int
    var bottom: Int

    init(_ left: Int, _ top: Int, _ right: Int, _ bottom: Int) {
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
    }

    /// The whole pixels around these sides. What is not a number, or is far from any screen, becomes its nearest edge.
    init(around left: Double, _ top: Double, _ right: Double, _ bottom: Double) {
        func whole(_ side: Double) -> Int { side.isNaN ? 0 : Int(min(1e6, max(-1e6, side))) }
        self.init(whole(left.rounded(.down)), whole(top.rounded(.down)), whole(right.rounded(.up)), whole(bottom.rounded(.up)))
    }

    var width: Int { right - left }
    var height: Int { bottom - top }
    var size: Int { isEmpty ? 0 : width * height }
    var isEmpty: Bool { right <= left || bottom <= top }

    func has(_ x: Int, _ y: Int) -> Bool { x >= left && x < right && y >= top && y < bottom }

    func has(_ other: Area) -> Bool {
        other.left >= left && other.top >= top && other.right <= right && other.bottom <= bottom
    }

    func touches(_ other: Area) -> Bool {
        left < other.right && other.left < right && top < other.bottom && other.top < bottom
    }

    /// What the two have in common; empty when nothing.
    func cut(to other: Area) -> Area {
        Area(max(left, other.left), max(top, other.top), min(right, other.right), min(bottom, other.bottom))
    }

    /// The smallest one with the two inside.
    func with(_ other: Area) -> Area {
        Area(min(left, other.left), min(top, other.top), max(right, other.right), max(bottom, other.bottom))
    }

    func wider(by pixels: Int) -> Area {
        Area(left - pixels, top - pixels, right + pixels, bottom + pixels)
    }

    /// At least half of it is inside `cover`.
    func isMostly(in cover: Area) -> Bool {
        let both = cut(to: cover)
        return !both.isEmpty && both.size * 2 >= size
    }
}
