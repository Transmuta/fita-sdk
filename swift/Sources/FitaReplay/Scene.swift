/// One flat piece of the picture. The picture is made only of these, drawn one over the other: nothing on the screen is
/// copied into it, except a `shown` piece, which the app chose.
struct Block: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        /// The background of something, in its own colour.
        case background
        /// A line of text or an icon: a colour that stands out from what is behind.
        case ink
        /// An image: a shade of what is behind, whatever is in it.
        case image
        /// What the SDK does not know: a fainter one.
        case unknown
        /// A field, a key, a switch, a web page, a video: always the same grey, which says nothing of what is in it.
        case quiet
        /// What darkens everything behind a dialog.
        case shade
        /// The mark under the selected tab.
        case mark
        /// What the app chose to show, as it is on the screen: its number among them.
        case shown(Int)
    }

    var kind: Kind
    let area: Area
    /// The colour its view says it has; 0 when it does not say.
    let colour: Colour

    var isShown: Bool {
        if case .shown = kind { return true }
        return false
    }
}

/// What was on the screen at one moment, as flat blocks, from back to front. No text is here, nor how long one is: only
/// where each thing was.
struct Scene: Sendable {
    /// Past this, what comes is not drawn, and so not seen.
    static let maxBlocks = 1500

    /// The whole screen of the app.
    let screen: Area
    /// How many pixels a point has.
    let density: Double
    private(set) var blocks: [Block] = []
    var keys: [Keypads.Key] = []
    /// How many pieces the app shows here.
    private(set) var shown = 0
    /// Where a touch is not told.
    private var closed: [Area] = []
    private var pads: [Area] = []

    init(screen: Area, density: Double) {
        self.screen = screen
        self.density = density
    }

    func points(_ pixels: Int) -> Int { Int((Double(pixels) / density).rounded()) }
    func pixels(_ points: Double) -> Int { Int((points * density).rounded()) }

    var isFull: Bool { blocks.count >= Scene.maxBlocks }

    mutating func add(_ kind: Block.Kind, _ area: Area, _ colour: Colour = 0) {
        if !area.isEmpty, !isFull { blocks.append(Block(kind: kind, area: area, colour: colour)) }
    }

    /// A piece that shows. Its number, or `nil` with no room for it.
    mutating func show(_ area: Area) -> Int? {
        guard !area.isEmpty, !isFull else { return nil }
        add(.shown(shown), area)
        shown += 1
        return shown - 1
    }

    /// Where nobody knows what is touched: a web page, a game, a keypad in a drawing. A small one cannot be a keypad.
    mutating func close(_ area: Area) {
        if area.width >= pixels(96), area.height >= pixels(96) { hush(area) }
    }

    /// Something to pick, and where a touch would say which one was.
    mutating func pick(_ area: Area) {
        add(.quiet, area)
        hush(area)
    }

    /// A touch there would say what the user answered.
    mutating func hush(_ area: Area) {
        if !area.isEmpty { closed.append(area) }
    }

    /// After all of it is here: the keypads lose what is in them, and get their keys, all alike.
    mutating func end() {
        let pads = Keypads.find(keys)
        self.pads = pads
        // what should be over a piece that shows may have had no room; and a key being pressed shows around its block
        if isFull || blocks.contains(where: { $0.isShown && pads.contains(where: $0.area.touches) }) { coverShown() }
        if pads.isEmpty { return }
        let isInPad = { (area: Area) in pads.contains { $0.has(area) } }
        blocks.removeAll { $0.kind != .shade && isInPad($0.area) }
        let edge = pixels(4)
        for key in keys where isInPad(key.area) { add(.quiet, key.area.wider(by: -edge)) }
        // with no room for its keys, a keypad is one block
        if isFull { for pad in pads { blocks.append(Block(kind: .quiet, area: pad, colour: 0)) } }
    }

    /// May where the finger went down be told?
    func mayTell(_ x: Int, _ y: Int) -> Bool {
        screen.has(x, y) && !pads.contains { $0.wider(by: pixels(8)).has(x, y) } && !closed.contains { $0.has(x, y) }
    }

    /// What the app chose to show is covered after all: a block like any other. Except the ones numbered in `copied`.
    mutating func coverShown(except copied: Set<Int> = []) {
        for i in blocks.indices {
            if case .shown(let number) = blocks[i].kind, !copied.contains(number) { blocks[i].kind = .unknown }
        }
        if copied.isEmpty { shown = 0 }
    }
}
