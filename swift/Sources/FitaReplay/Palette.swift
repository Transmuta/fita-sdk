/// A colour with how much it lets through: `0xAARRGGBB`.
typealias Colour = UInt32

/// The colour of each block, from what the views say of theirs: the screen itself is not looked at.
///
/// Few colours come out, on purpose. A text only says whether it is grey or of which family of colours, so that its exact
/// tone does not tell what is written.
enum Palette {
    static let quiet: Colour = 0xFFA0_A0A0
    static let paper: Colour = 0xFFFF_FFFF

    /// The colours of `blocks`, each over the ones before it.
    static func colours(_ blocks: [Block]) -> [Colour] {
        var grounds: [(area: Area, colour: Colour)] = []
        return blocks.map { block in
            let behind = { Palette.behind(block.area, grounds) }
            let colour: Colour
            switch block.kind {
            case .quiet: colour = quiet
            case .shade: return shade(block, &grounds)
            case .background: colour = block.colour == 0 ? away(behind(), 0.06) : few(over(block.colour, behind()))
            case .image: colour = away(behind(), 0.22)
            case .unknown: colour = away(behind(), 0.12)
            case .ink: return ink(over: behind(), block.colour)
            case .mark: return ink(over: behind(), 0)
            case .shown: colour = behind()
            }
            grounds.append((block.area, colour))
            return colour
        }
    }

    /// What is behind it gets darker too, for the blocks that come next.
    private static func shade(_ block: Block, _ grounds: inout [(area: Area, colour: Colour)]) -> Colour {
        for i in grounds.indices where block.area.has(grounds[i].area) {
            grounds[i].colour = over(block.colour, grounds[i].colour)
        }
        return block.colour
    }

    /// The last one under the middle of `area`.
    private static func behind(_ area: Area, _ grounds: [(area: Area, colour: Colour)]) -> Colour {
        let x = (area.left + area.right) / 2
        let y = (area.top + area.bottom) / 2
        return grounds.last { $0.area.has(x, y) }?.colour ?? paper
    }

    /// What a text of the colour `seen` looks like over `behind`: grey, or one of six colours.
    static func ink(over behind: Colour, _ seen: Colour) -> Colour {
        let channels = [seen >> 16 & 0xFF, seen >> 8 & 0xFF, seen & 0xFF]
        let most = channels.max() ?? 0
        let least = channels.min() ?? 0
        let grey = away(behind, 0.45)
        if most - least < 70 { return grey }
        // red, yellow, green, cyan, blue and purple, by which channels are above the middle
        let family = channels.reduce(Colour(0)) { $0 << 8 | ($1 > (most + least) / 2 ? 0xFF : 0) }
        return mix(grey, family, 0.35)
    }

    /// In 32 tones for each channel.
    private static func few(_ colour: Colour) -> Colour {
        each(colour, colour) { tone, _ in (tone >> 3) * 255 / 31 }
    }

    /// `colour`, with what it lets through of `behind`.
    static func over(_ colour: Colour, _ behind: Colour) -> Colour {
        mix(behind, colour, Double(colour >> 24) / 255)
    }

    private static func isDark(_ colour: Colour) -> Bool {
        (colour >> 16 & 0xFF) * 299 + (colour >> 8 & 0xFF) * 587 + (colour & 0xFF) * 114 < 128_000
    }

    /// `colour` moved to white, when it is dark, or to black.
    private static func away(_ colour: Colour, _ how: Double) -> Colour {
        mix(colour, isDark(colour) ? 0xFF_FFFF : 0, how)
    }

    private static func mix(_ a: Colour, _ b: Colour, _ how: Double) -> Colour {
        each(a, b) { from, to in UInt32((Double(from) + (Double(to) - Double(from)) * how).rounded()) }
    }

    /// Opaque, with each channel made of the ones of `a` and `b`.
    private static func each(_ a: Colour, _ b: Colour, _ make: (UInt32, UInt32) -> UInt32) -> Colour {
        [16, 8, 0].reduce(0xFF) { $0 << 8 | make(a >> $1 & 0xFF, b >> $1 & 0xFF) }
    }
}
