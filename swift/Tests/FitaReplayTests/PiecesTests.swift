import Foundation
import XCTest

@testable import Fita
@testable import FitaReplay

final class PiecesTests: XCTestCase {
    private let screen = Area(0, 0, 1080, 2400)
    private let white: Colour = 0xFFFF_FFFF

    private func scene() -> Scene { Scene(screen: screen, density: 3) }

    private func keypad(_ scene: inout Scene, _ label: Keypads.Label) {
        for row in 0..<4 {
            for column in 0..<3 {
                let area = Area(column * 360, 1200 + row * 200, column * 360 + 340, 1390 + row * 200)
                scene.add(.ink, area.wider(by: -60))
                scene.keys.append(.init(area: area, label: label))
            }
        }
    }

    // MARK: - The blocks

    /// From one character to six, the block is the same: neither a code nor the end of a card says how long it is.
    func testAShortTextDoesNotSayItsLength() {
        for (side, from, to) in [(Lines.Side.left, 500, 560), (.middle, 480, 540), (.right, 460, 520)] {
            let one = Lines.block(Area(500, 100, 520, 150), side, in: screen)
            let three = Lines.block(Area(from, 100, to, 150), side, in: screen)
            XCTAssertEqual(one, three)
        }
        let long = Lines.block(Area(0, 100, 900, 150), .left, in: screen)
        XCTAssertGreaterThanOrEqual(long.width, 900)
        XCTAssertLessThan(long.height, 50)
        XCTAssertEqual(Lines.block(Area(0, 100, 1070, 150), .left, in: screen).right, 1080)
    }

    func testAnAreaOfNonsenseIsStillAnArea() {
        XCTAssertEqual(Area(around: .nan, -.infinity, 0.2, .infinity), Area(0, -1_000_000, 1, 1_000_000))
        XCTAssertEqual(Area(5, 5, 1, 9).size, 0)
        XCTAssertFalse(Area(0, 0, 0, 0).isMostly(in: screen))
    }

    func testTheWidthOfATextIsGuessedByItsCharacters() {
        let one = Lines.guess("Balance 47119034", size: 20, in: 400)
        XCTAssertEqual(one.width, 170, accuracy: 15)
        XCTAssertEqual(one.lines, 1)
        // what is written is not told
        XCTAssertEqual(one.width, Lines.guess("Balance 11111111", size: 20, in: 400).width)
        let long = Lines.guess(String(repeating: "word ", count: 40), size: 10, in: 300)
        XCTAssertEqual(long.width, 300)
        XCTAssertEqual(long.lines, 4)
        XCTAssertEqual(Lines.guess("one\n\nthree", size: 10, in: 300).lines, 3)
        XCTAssertEqual(Lines.guess("日本語", size: 10, in: 300).width, 30)
        XCTAssertEqual(Lines.guess("a", size: 10, in: 0).lines, 0)
        XCTAssertEqual(Lines.guess(String(repeating: "\n", count: 1_000_000), size: 10, in: 300).lines, 4001)
    }

    func testATextIsGreyOrOfOneOfSixColours() {
        let seen = Set(stride(from: Colour(0), to: 0xFF_FFFF, by: 4099).map { Palette.ink(over: white, $0) })
        XCTAssertLessThanOrEqual(seen.count, 7)
        XCTAssertNotEqual(Palette.ink(over: white, 0), Palette.ink(over: 0xFF00_0000, 0))
    }

    func testTheColourOfABlockIsOfItsViewAndOfWhatIsBehind() {
        let small = Area(100, 100, 200, 200)
        func colour(_ kind: Block.Kind, _ own: Colour = 0, over behind: Colour = 0xFFFF_FFFF) -> Colour {
            Palette.colours([Block(kind: .background, area: screen, colour: behind), Block(kind: kind, area: small, colour: own)])[1]
        }
        XCTAssertEqual(Palette.colours([Block(kind: .background, area: screen, colour: 0xFFFA_FBFC)]), [white])  // in 32 tones
        XCTAssertEqual(colour(.background, 0xFF10_2A3B), 0xFF10_2939)
        XCTAssertEqual(colour(.quiet, 0xFFFF_0000), Palette.quiet)
        XCTAssertEqual(colour(.ink, 0xFFD0_1010), Palette.ink(over: white, 0xFFD0_1010))
        XCTAssertEqual(colour(.mark), Palette.ink(over: white, 0))
        XCTAssertEqual(colour(.shown(0)), white)
        XCTAssertEqual(Set([colour(.image), colour(.unknown), colour(.background), white]).count, 4)
        // whatever the image is, it only has the colour of what is behind it
        XCTAssertEqual(colour(.image), colour(.image, 0xFF12_3456))
        XCTAssertNotEqual(colour(.image), colour(.image, over: 0xFF00_0000))
    }

    /// The shade behind a dialog also darkens what comes from what is behind it.
    func testWhatComesOverAShadeIsOverSomethingDarker() {
        let blocks = [Block(kind: .background, area: screen, colour: white), Block(kind: .shade, area: screen, colour: 0x8000_0000)]
        let ink = Block(kind: .ink, area: Area(0, 0, 100, 100), colour: 0)
        let colours = Palette.colours(blocks + [ink])
        XCTAssertEqual(colours[1], 0x8000_0000)
        XCTAssertNotEqual(colours[2], Palette.colours([blocks[0], ink])[1])
    }

    func testAScreenHasALimitOfBlocks() {
        var scene = scene()
        scene.add(.ink, Area(5, 5, 5, 9))  // nothing to draw
        XCTAssertTrue(scene.blocks.isEmpty)
        for _ in 0..<2000 { scene.add(.ink, Area(0, 0, 9, 9)) }
        XCTAssertEqual(scene.blocks.count, Scene.maxBlocks)
        XCTAssertNil(scene.show(Area(0, 0, 9, 9)))
        XCTAssertEqual(scene.points(1080), 360)
        XCTAssertEqual(scene.pixels(10), 30)
        // the keys come after, and still nothing says which one it was
        keypad(&scene, .one)
        scene.end()
        XCTAssertEqual(scene.blocks.last?.kind, .quiet)
        XCTAssertTrue(scene.blocks.last?.area.width ?? 0 > 1000)
    }

    // MARK: - Where a touch is not told

    func testWhatAKeyIs() {
        for one in ["1", " 7 ", "2\nABC", "9 WXYZ", "*"] { XCTAssertEqual(Keypads.Label(one), .one, one) }
        for more in ["OK", "12", "2 items", "Pay"] { XCTAssertEqual(Keypads.Label(more), .more, more) }
        for none in [nil, "", "  "] { XCTAssertEqual(Keypads.Label(none), .none) }
    }

    /// An option is grey whether it was picked or not, and a touch on it is not told.
    func testAnOptionSaysNothing() {
        var scene = scene()
        scene.pick(Area(100, 100, 160, 130))
        scene.pick(Area(100, 100, 100, 130))
        XCTAssertEqual(scene.blocks.map(\.kind), [.quiet])
        XCTAssertFalse(scene.mayTell(110, 110))
        XCTAssertTrue(scene.mayTell(300, 300))
        XCTAssertFalse(scene.mayTell(2000, 300))  // out of the screen
    }

    /// Where the finger goes on a keypad is what was typed: it is not told, and all the keys look alike.
    func testATouchOnAKeypadIsNotTold() {
        for label in [Keypads.Label.one, .none] {
            var scene = scene()
            scene.add(.ink, Area(100, 100, 500, 160))
            keypad(&scene, label)
            scene.end()
            XCTAssertFalse(scene.mayTell(200, 1300))
            XCTAssertFalse(scene.mayTell(350, 1395))  // between two keys
            XCTAssertTrue(scene.mayTell(200, 120))
            XCTAssertEqual(scene.blocks.filter { $0.area.top > 1000 }.map(\.kind), Array(repeating: .quiet, count: 12))
        }
    }

    func testTheDeleteKeyIsOfTheKeypadAndAListOfProductsIsNot() {
        var pad = scene()
        keypad(&pad, .one)
        pad.keys.append(.init(area: Area(0, 2000, 340, 2190), label: .more))  // right below
        pad.end()
        XCTAssertFalse(pad.mayTell(100, 2100))

        var list = scene()
        for i in 0..<12 {
            let (x, y) = (i % 3 * 360, i / 3 * 200)
            list.keys.append(.init(area: Area(x, y, x + 340, y + 190), label: .more))
        }
        for i in 0..<9 { list.keys.append(.init(area: Area(i * 100, 2000, i * 100 + 90, 2090), label: .none)) }  // a row of icons
        list.end()
        XCTAssertTrue(list.mayTell(100, 100))
        XCTAssertTrue(list.mayTell(150, 2050))
    }

    func testALoneKeyWithOneCharacterIsNotToldEither() {
        var scene = scene()
        scene.keys.append(.init(area: Area(0, 0, 100, 100), label: .one))
        scene.end()
        XCTAssertFalse(scene.mayTell(50, 50))
        XCTAssertTrue(scene.mayTell(500, 500))
    }

    func testWhatDrawsItselfIsNotToldWhenItIsLarge() {
        var scene = scene()
        scene.close(Area(0, 0, 600, 600))
        scene.close(Area(0, 1000, 100, 1100))  // an icon
        scene.end()
        XCTAssertFalse(scene.mayTell(10, 10))
        XCTAssertTrue(scene.mayTell(50, 1050))
    }

    // MARK: - What shows

    func testWhatWasShownIsCoveredWhenThePixelsCannotBeUsed() {
        var scene = scene()
        XCTAssertEqual(scene.show(Area(0, 0, 100, 100)), 0)
        XCTAssertEqual(scene.show(Area(0, 200, 100, 300)), 1)
        XCTAssertNil(scene.show(Area(0, 0, 0, 0)))
        scene.coverShown(except: [1])
        XCTAssertEqual(scene.blocks.map(\.kind), [.unknown, .shown(1)])
        scene.coverShown()
        XCTAssertEqual(scene.blocks.map(\.kind), [.unknown, .unknown])
        XCTAssertEqual(scene.shown, 0)
    }

    /// A key being pressed shows around its block, and what should be over the piece may not have had room.
    func testAPieceUnderAKeypadOrOnAFullScreenIsCovered() {
        var pad = scene()
        _ = pad.show(Area(0, 1000, 1080, 1300))
        keypad(&pad, .one)
        pad.end()
        XCTAssertEqual(pad.shown, 0)
        var full = scene()
        _ = full.show(Area(0, 0, 100, 100))
        for _ in 0..<2000 { full.add(.quiet, Area(0, 0, 9, 9)) }
        full.end()
        XCTAssertEqual(full.shown, 0)
    }

    // MARK: - The picture

    func testThePictureHasTheSizeOfTheContract() throws {
        let rules = try contract()["image_rules"]?.text ?? ""
        for number in ["480", "2400"] { XCTAssertTrue(rules.contains(number), rules) }
        XCTAssertEqual(Drawing.scale(screen), 480.0 / 1080, accuracy: 0.001)
        XCTAssertEqual(Drawing.scale(Area(0, 0, 400, 700)), 1)
        let tall = Drawing(Scene(screen: Area(0, 0, 1000, 9000), density: 2))
        XCTAssertLessThanOrEqual(tall.height, 2400)
        let wide = Drawing(Scene(screen: Area(0, 0, 9000, 1000), density: 2))
        XCTAssertLessThanOrEqual(wide.width, 480)
    }

    func testADrawingHasOnlyTheBlocks() {
        var scene = Scene(screen: Area(100, 0, 1180, 2400), density: 3)  // beside another app
        scene.add(.background, Area(100, 0, 1180, 2400), white)
        scene.add(.ink, Area(400, 300, 700, 360), 0xFF00_0000)
        _ = scene.show(Area(400, 600, 700, 900))
        let drawing = Drawing(scene)
        XCTAssertEqual([drawing.width, drawing.height], [480, 1066])
        XCTAssertEqual(drawing.pieces.map(\.shown), [nil, nil, 0])
        XCTAssertEqual(drawing.pieces[1].left, 400.0 / 3, accuracy: 0.001)
        XCTAssertEqual(drawing.pieces[1].round, 6)
        XCTAssertEqual(drawing.pieces[0].round, 0)
        XCTAssertEqual(drawing, Drawing(scene))
        scene.add(.quiet, Area(400, 1000, 700, 1100))
        XCTAssertNotEqual(drawing, Drawing(scene))
    }

    func testWhatHappenedIsDoneInOrderAndAtOnceWhenAsked() {
        let later = Locked<[Inbox.Work]>([])
        let done = Locked<[Int]>([])
        let inbox = Inbox { work in later.withLock { $0.append(work) } }
        inbox.add { done.withLock { $0.append(1) } }
        inbox.add { done.withLock { $0.append(2) } }
        XCTAssertTrue(done.withLock { $0.isEmpty })
        inbox.now { done.withLock { $0.append(3) } }
        for work in later.withLock({ $0 }) { work() }
        XCTAssertEqual(done.withLock { $0 }, [1, 2, 3])
    }
}
