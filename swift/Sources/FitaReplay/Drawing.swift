import Foundation

/// The picture, ready to be drawn: its size and what goes in it, from back to front. It is the whole of what is drawn.
struct Drawing: Hashable, Sendable {
    struct Piece: Hashable, Sendable {
        let left: Double
        let top: Double
        let width: Double
        let height: Double
        let colour: Colour
        /// Of the corners.
        let round: Double
        /// The number of the piece the app shows, whose pixels go here.
        let shown: Int?
    }

    // `image_rules` in contract/device_replay.json
    private static let width = 480.0
    private static let maxSide = 2400.0
    private static let maxPixels = 2_600_000.0
    static let maxBytes = 160 * 1024
    static let quality = 0.10
    /// For a picture that does not fit.
    static let lowQuality = 0.03

    let width: Int
    let height: Int
    let pieces: [Piece]

    /// How many pixels of the picture one of the screen is.
    static func scale(_ screen: Area) -> Double {
        let width = Double(max(1, screen.width))
        let height = Double(max(1, screen.height))
        return min(1, Drawing.width / width, maxSide / max(width, height), (maxPixels / (width * height)).squareRoot())
    }

    init(_ scene: Scene) {
        let screen = scene.screen
        let scale = Drawing.scale(screen)
        width = max(1, Int(Double(screen.width) * scale))
        height = max(1, Int(Double(screen.height) * scale))
        pieces = zip(scene.blocks, Palette.colours(scene.blocks)).map { block, colour in
            let area = block.area
            let height = Double(area.height) * scale
            let width = Double(area.width) * scale
            var shown: Int?
            if case .shown(let number) = block.kind { shown = number }
            return Piece(
                left: Double(area.left - screen.left) * scale, top: Double(area.top - screen.top) * scale, width: width, height: height,
                // what is behind a covered one, at its corners, could be of the user's
                colour: colour, round: block.kind == .ink ? min(6, height / 4, width / 4) : 0, shown: shown)
        }
    }
}
