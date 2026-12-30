/// Who can look at the views: `UIKit`, on the main thread.
protocol Eyes {
    associatedtype View

    func look(at view: View) -> Look
    /// The ones inside it, from back to front.
    func inside(_ view: View) -> [View]
    /// Is it, or something it is in, on its way somewhere? What the screen has is not yet where the view says.
    func isMoving(_ view: View) -> Bool
}

/// Reads the views of a window into a `Scene`: it looks at where each thing is and at nothing else. What it does not know
/// becomes one block, and what is typed, always the same one.
struct Reader<Seer: Eyes> {
    /// A piece the app shows, whose pixels are to be copied.
    struct Piece {
        let number: Int
        let view: Seer.View
        /// Where the whole view is, and how much of it is seen.
        let whole: Area
        let seen: Area
        /// It can be copied: nothing in it is moving, and it is not turned.
        var isSteady: Bool
    }

    /// What the views above decide for the ones below.
    private struct Held {
        var move: Move
        var limit: Area
        /// The piece the app shows that this is in.
        var piece: Int?
        var isInSwiftUI = false
        var depth = 0
        /// The covered ones beside this one, by a framework that lifts what is in one.
        var covered: [Area] = []
    }

    /// What can be touched, while what is inside it is read.
    private struct Key {
        let area: Area
        var label = Keypads.Label.none
        var texts = 0
    }

    private static var maxDepth: Int { 100 }
    private static var maxLines: Int { 40 }

    private let sight: Seer
    private(set) var scene: Scene
    private(set) var pieces: [Piece] = []
    private var window: Area
    private var key: Key?

    init(_ sight: Seer, _ scene: Scene) {
        self.sight = sight
        self.scene = scene
        window = scene.screen
    }

    /// `move`: from the coordinates the window is in to the pixels of the screen.
    mutating func read(window root: Seer.View, _ move: Move) {
        key = nil
        let look = sight.look(at: root)
        window = look.move.then(move).area(look.bounds).cut(to: scene.screen)
        var held = Held(move: move, limit: scene.screen)
        view(root, look, &held)
    }

    /// The keyboard is of the system: only where it is.
    mutating func cover(_ area: Area) {
        scene.pick(area.cut(to: scene.screen))
    }

    mutating func end() {
        scene.end()
        if scene.shown == 0 { pieces = [] }
    }

    private mutating func view(_ view: Seer.View, _ look: Look, _ held: inout Held) {
        guard look.isSeen, held.depth <= Self.maxDepth, !scene.isFull else { return }
        let move = look.move.then(held.move)
        let whole = move.area(look.bounds)
        let seen = whole.cut(to: held.limit)
        if seen.isEmpty, look.isClipping || look.role != .usual { return }
        if held.covered.contains(where: { seen.isMostly(in: $0) }) { return }

        if isCovered(look, seen) {
            if look.mayLift { held.covered.append(seen) }
            return
        }
        var next = Held(move: move, limit: look.isClipping ? seen : held.limit, piece: held.piece, depth: held.depth + 1)
        next.isInSwiftUI = held.isInSwiftUI || look.role == .swiftUI
        if look.choice == true, held.piece == nil, let number = scene.show(seen) {
            next.piece = number
            let isSteady = move.isStraight(scene.density) && !sight.isMoving(view)
            pieces.append(Piece(number: number, view: view, whole: whole, seen: seen, isSteady: isSteady))
        } else if let piece = held.piece, sight.isMoving(view) {
            pieces[piece].isSteady = false
        }

        let around = key
        let isKey = look.isTouchable && isKeySized(whole)
        if isKey { key = Key(area: seen) }
        if case .text(let text) = look.content { spell(text.label, seen) }
        if next.piece == nil { draw(look, move, whole, seen, next) }
        if look.role == .swiftUI { scene.hush(seen) }
        let isLeaf = inside(view, look, &next)
        // nobody knows what is where in a drawing, unless it is the back of other views
        if isLeaf, case .drawing = look.content { scene.close(seen) }
        if next.piece == nil, let mark = look.mark { self.mark(move.area(mark).cut(to: next.limit)) }
        if isKey, let key {
            scene.keys.append(.init(area: seen, label: key.texts == 0 ? look.said : key.label))
            self.key = around
        }
    }

    /// Never shown, not even in a piece the app shows: one block, and nothing in it is looked at.
    private mutating func isCovered(_ look: Look, _ seen: Area) -> Bool {
        switch look.role {
        case .picked: scene.pick(seen)
        case .field: scene.add(.quiet, seen)
        case .elsewhere:
            scene.add(.quiet, seen)
            scene.close(seen)
        default:
            guard look.choice == false else { return false }
            scene.add(.quiet, seen)
            scene.close(seen)
        }
        return true
    }

    /// `true` when there is nothing inside it.
    private mutating func inside(_ view: Seer.View, _ look: Look, _ held: inout Held) -> Bool {
        let views = sight.inside(view).map { ($0, sight.look(at: $0)) }
        let options = look.role == .tabs || look.isChosen ? nil : views.first { $1.isChosen && $1.isSeen && $1.isTouchable }?.1.likeness
        // `sorted` keeps the order of the ones at the same level
        for (inner, look) in views.sorted(by: { $0.1.level < $1.1.level }) {
            // with one of a group chosen, the ones like it all look the same: which one is what the user answered
            if let options, look.likeness == options, look.isSeen {
                scene.pick(look.move.then(held.move).area(look.bounds).cut(to: held.limit))
            } else {
                self.view(inner, look, &held)
            }
        }
        return views.isEmpty
    }

    // MARK: - What a view shows by itself

    private mutating func draw(_ look: Look, _ move: Move, _ whole: Area, _ seen: Area, _ held: Held) {
        if look.role == .swiftUI {
            background(look, seen)
            return scene.add(.unknown, seen)
        }
        // what SwiftUI puts around its own things would tell of them
        if !held.isInSwiftUI { background(look, seen) }
        if look.role == .text { return scene.add(.ink, Lines.block(whole, .left, in: across(seen)), 0xFF00_0000) }
        switch look.content {
        case .nothing: break
        case .text(let text):
            for line in text.lines.prefix(Self.maxLines) {
                let area = move.area(line)
                if !area.cut(to: seen).isEmpty { scene.add(.ink, Lines.block(area, text.side, in: across(seen)), text.colour) }
            }
        case .image(let tint):
            if held.isInSwiftUI { break }
            let icon = scene.pixels(48)
            if seen.width <= icon, seen.height <= icon {
                scene.add(.ink, seen.wider(by: -min(seen.width, seen.height) / 5), tint)
            } else {
                scene.add(.image, seen)
            }
        case .drawing:
            if held.isInSwiftUI { break }
            scene.add(.unknown, seen)
        case .progress:
            let line = min(seen.height, scene.pixels(6))
            let top = (seen.top + seen.bottom - line) / 2
            scene.add(.quiet, Area(seen.left, top, seen.right, top + line))
        }
    }

    /// What lets see through and is most of the window is the shade behind a dialog.
    private mutating func background(_ look: Look, _ seen: Area) {
        let alpha = look.background >> 24
        if alpha == 0 { return }
        scene.add(alpha < 255 && seen.size * 2 >= window.size ? .shade : .background, seen, look.background)
    }

    private mutating func mark(_ tab: Area) {
        scene.add(.mark, Area(tab.left, tab.bottom - scene.pixels(4), tab.right, tab.bottom))
    }

    /// From side to side of the button it is in, or of the window: a view as wide as its text would cut the bar where the
    /// text ends.
    private func across(_ seen: Area) -> Area {
        let around = key?.area ?? window
        return Area(around.left, seen.top, around.right, seen.bottom)
    }

    // MARK: - The keypads

    private func isKeySized(_ area: Area) -> Bool {
        area.width * 2 <= scene.screen.width && area.height <= scene.pixels(140)
    }

    private mutating func spell(_ label: Keypads.Label, _ seen: Area) {
        if var key {
            key.label = key.texts == 0 ? label : .more
            key.texts += 1
            self.key = key
        } else if label == .one {
            // the app may hear the touch somewhere else
            scene.keys.append(.init(area: seen, label: label))
        }
    }
}
