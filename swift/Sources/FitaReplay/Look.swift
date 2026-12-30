/// What one view is, as far as covering it goes. It has no text and no image: only where they are.
struct Look: Sendable {
    /// Who decides how it is drawn.
    enum Role: Sendable {
        /// It shows what is in `content`, and then the views inside it.
        case usual
        /// For typing, and what the user typed: always the same grey, and nothing inside it is looked at.
        case field
        /// Something to pick, whose look says whether it was: the same grey, and a touch on it is not told.
        case picked
        /// What it shows is not the app's views (a web page, a map, a video, the camera), or nobody knows: the same grey.
        case elsewhere
        /// SwiftUI, which does not say what is in it: one block, and only the views of UIKit inside it are read.
        case swiftUI
        /// It writes a text by itself, and how is not known: one bar.
        case text
        /// Tabs: which one is selected is where the user is, and not what they answered.
        case tabs
    }

    enum Content: Sendable {
        case nothing
        case text(Text)
        /// The colour it is painted with; 0 for one with its own.
        case image(tint: Colour)
        /// It draws itself, and nobody knows what.
        case drawing
        /// How far something is, which may be of the user's.
        case progress
    }

    struct Text: Sendable {
        /// Each line, in the coordinates of the view.
        var lines: [Frame]
        var side: Lines.Side
        var colour: Colour
        /// What it would be in a keypad.
        var label: Keypads.Label
    }

    var role = Role.usual
    var isSeen = true
    /// In its own coordinates: the corner of a view that scrolls is where it is now.
    var bounds = Frame()
    /// From its own coordinates to the ones of the view it is in.
    var move = Move()
    /// How far to the front, among the ones beside it.
    var level = 0.0
    /// It cuts what is inside it at its edges.
    var isClipping = false
    /// The app said to show it (`true`) or to cover it (`false`).
    var choice: Bool?
    var background: Colour = 0
    var content = Content.nothing
    /// It hears touches.
    var isTouchable = false
    /// Among the ones beside it, the one that is picked.
    var isChosen = false
    /// What the ones that are options like it have in common; `nil` for a view of a kind that anything can be.
    var likeness: ObjectIdentifier?
    /// What a screen reader says of it would be, in a keypad.
    var said = Keypads.Label.none
    /// The place of the selected tab, in its own coordinates.
    var mark: Frame?
    /// A framework may take what is in it out of it, to the place right after it.
    var mayLift = false
}

/// A rectangle as a view says it.
struct Frame: Sendable {
    var x = 0.0
    var y = 0.0
    var width = 0.0
    var height = 0.0
}

/// How the coordinates of a view become others: moved, turned, larger.
struct Move: Sendable {
    var a = 1.0
    var b = 0.0
    var c = 0.0
    var d = 1.0
    var x = 0.0
    var y = 0.0

    /// This one, and then `next`.
    func then(_ next: Move) -> Move {
        Move(
            a: a * next.a + b * next.c, b: a * next.b + b * next.d, c: c * next.a + d * next.c, d: c * next.b + d * next.d,
            x: x * next.a + y * next.c + next.x, y: x * next.b + y * next.d + next.y)
    }

    /// The box around `frame` after it.
    func area(_ frame: Frame) -> Area {
        let corners = [(0.0, 0.0), (1, 0), (0, 1), (1, 1)].map { across, down -> (x: Double, y: Double) in
            let (fromX, fromY) = (frame.x + across * frame.width, frame.y + down * frame.height)
            return (fromX * a + fromY * c + x, fromX * b + fromY * d + y)
        }
        let (across, down) = (corners.map(\.x), corners.map(\.y))
        return Area(around: across.min() ?? 0, down.min() ?? 0, across.max() ?? 0, down.max() ?? 0)
    }

    /// Neither turned nor of another size than `scale`: its pixels go straight into the picture.
    func isStraight(_ scale: Double) -> Bool {
        abs(a - scale) < 0.001 && abs(d - scale) < 0.001 && abs(b) < 0.001 && abs(c) < 0.001
    }
}
