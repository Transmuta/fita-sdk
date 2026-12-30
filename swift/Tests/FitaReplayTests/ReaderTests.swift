import XCTest

@testable import FitaReplay

/// A view that does not exist: what it is, and what is in it.
private final class Fake {
    var look: Look
    let views: [Fake]
    var isMoving = false

    init(
        _ x: Double = 0, _ y: Double = 0, _ width: Double = 360, _ height: Double = 800, _ views: [Fake] = [],
        _ change: (inout Look) -> Void = { _ in }
    ) {
        look = Look()
        look.bounds = Frame(width: width, height: height)
        look.move = Move(x: x, y: y)
        change(&look)
        self.views = views
    }

    static func label(_ words: String, _ x: Double, _ y: Double, _ width: Double = 100, _ height: Double = 20) -> Fake {
        Fake(x, y, width, height) {
            $0.content = .text(.init(lines: [Frame(width: width, height: height)], side: .left, colour: 0xFF00_0000, label: .init(words)))
        }
    }

    static func button(_ words: String, _ x: Double, _ y: Double, _ width: Double = 100, _ height: Double = 50) -> Fake {
        Fake(x, y, width, height, [label(words, 40, 15, 20)]) { $0.isTouchable = true }
    }
}

private struct FakeEyes: Eyes {
    func look(at view: Fake) -> Look { view.look }
    func inside(_ view: Fake) -> [Fake] { view.views }
    func isMoving(_ view: Fake) -> Bool { view.isMoving }
}

/// What is drawn of each thing a screen may have, and where a touch is told. No test here needs a phone.
final class ReaderTests: XCTestCase {
    private let screen = Area(0, 0, 1080, 2400)
    private typealias FakeReader = Reader<FakeEyes>

    private func read(_ views: [Fake], windows: [[Fake]] = [], _ then: (inout FakeReader) -> Void = { _ in }) -> FakeReader {
        var reader = FakeReader(FakeEyes(), Scene(screen: screen, density: 3))
        for views in [views] + windows { reader.read(window: Fake(0, 0, 360, 800, views), Move(a: 3, d: 3)) }
        then(&reader)
        reader.end()
        return reader
    }

    private func kinds(_ views: [Fake]) -> [Block.Kind] { read(views).scene.blocks.map(\.kind) }

    private func role(_ role: Look.Role, _ inner: [Fake] = [], _ change: (inout Look) -> Void = { _ in }) -> Fake {
        Fake(20, 100, 200, 200, inner) {
            $0.role = role
            change(&$0)
        }
    }

    // MARK: - What is never seen

    /// The block is the same whatever is in it, and nothing inside is looked at.
    func testAFieldSaysNothing() {
        let one = read([role(.field, [.label("a", 0, 0)]) { $0.isTouchable = true }]).scene
        let other = read([role(.field, [.label("a much longer text", 0, 0, 180)]) { $0.background = 0xFFFF_0000 }]).scene
        XCTAssertEqual(one.blocks, other.blocks)
        XCTAssertEqual(one.blocks.map(\.kind), [.quiet])
        XCTAssertTrue(one.mayTell(300, 600))  // that it was touched says nothing
    }

    func testWhatIsFromSomewhereElseIsOneBlockAndTheTouchIsNotTold() {
        let scene = read([role(.elsewhere, [.label("a", 0, 0)])]).scene
        XCTAssertEqual(scene.blocks, [Block(kind: .quiet, area: Area(60, 300, 660, 900), colour: 0)])
        XCTAssertFalse(scene.mayTell(300, 600))
        XCTAssertTrue(scene.mayTell(300, 1200))
    }

    func testASwitchLooksTheSameOnAndOff() {
        let on = read([role(.picked, [Fake(100, 0, 20, 20) { $0.background = 0xFF00_FF00 }])]).scene
        let off = read([role(.picked, [Fake(0, 0, 20, 20)])]).scene
        XCTAssertEqual(on.blocks, off.blocks)
        XCTAssertFalse(on.mayTell(300, 600))
    }

    /// Which one of a group is chosen is what the user answered.
    func testAGroupWithOneChosenIsAllAlike() {
        final class Option {}
        let kind = ObjectIdentifier(Option.self)
        func options(_ chosen: Int) -> [Fake] {
            (0..<3).map { i in
                let option = Fake.button("yes", 0, Double(i) * 60, 300)
                option.look.likeness = kind
                option.look.isChosen = i == chosen
                option.look.background = i == chosen ? 0xFF00_00FF : 0
                return option
            } + [.label("title", 0, 400)]
        }
        let (first, second) = (read(options(0)).scene, read(options(2)).scene)
        XCTAssertEqual(first.blocks, second.blocks)
        XCTAssertEqual(first.blocks.map(\.kind), [.quiet, .quiet, .quiet, .ink])
        XCTAssertFalse(first.mayTell(100, 250))
        // with none chosen, they are what they are
        XCTAssertTrue(read(options(9)).scene.mayTell(100, 250))
    }

    /// With the pixels of what is inside unknown, one block, and only what UIKit draws in it is read, without its colours.
    func testSwiftUIIsOneBlock() {
        let icon = Fake(0, 60, 30, 30) { $0.content = .image(tint: 0xFFFF_0000) }
        let drawing = Fake(0, 100, 30, 30) { $0.content = .drawing }
        let field = Fake(0, 140, 100, 30) { $0.role = .field }
        let red = Fake(0, 0, 50, 50) { $0.background = 0xFFFF_0000 }
        let scene = read([role(.swiftUI, [red, icon, drawing, field]) { $0.background = 0xFFFF_FFFF }]).scene
        XCTAssertEqual(scene.blocks.map(\.kind), [.background, .unknown, .quiet])
        XCTAssertFalse(scene.mayTell(300, 600))
        // the app may say that it shows
        XCTAssertEqual(kinds([role(.swiftUI, [red, field]) { $0.choice = true }]), [.shown(0), .quiet])
    }

    func testWhatDrawsItselfIsAnUnknown() {
        let alone = read([role(.usual) { $0.content = .drawing }]).scene
        XCTAssertEqual(alone.blocks.map(\.kind), [.unknown])
        XCTAssertFalse(alone.mayTell(300, 600))
        let back = read([role(.usual, [.button("Pay", 0, 0)]) { $0.content = .drawing }]).scene
        XCTAssertTrue(back.mayTell(300, 600))
    }

    // MARK: - What is drawn

    func testATextIsABarInItsButtonAndAnImageIsAShade() {
        let button = read([.button("OK", 10, 10, 100, 50)]).scene
        XCTAssertEqual(button.blocks.map(\.kind), [.ink])
        XCTAssertLessThanOrEqual(button.blocks[0].area.right, 330)
        XCTAssertTrue(button.mayTell(100, 100))
        XCTAssertEqual(kinds([Fake(0, 0, 200, 200) { $0.content = .image(tint: 0) }]), [.image])
        XCTAssertEqual(kinds([Fake(0, 0, 24, 24) { $0.content = .image(tint: 0) }]), [.ink])
        XCTAssertEqual(kinds([role(.text)]), [.ink])
        XCTAssertEqual(kinds([Fake(0, 0, 200, 40) { $0.content = .progress }]), [.quiet])
        let many = Fake(0, 0, 200, 700) {
            let lines = (0..<90).map { Frame(y: Double($0) * 7, width: 200, height: 7) }
            $0.content = .text(.init(lines: lines, side: .middle, colour: 0, label: .more))
        }
        XCTAssertEqual(kinds([many]).count, 40)
    }

    func testWhatIsNotOnTheScreenIsNotDrawn() {
        XCTAssertTrue(kinds([role(.field) { $0.isSeen = false }, Fake(0, 900, 100, 100) { $0.background = 0xFFFF_FFFF }]).isEmpty)
        // past the edge of what cuts it, and in the same place where nothing does
        let far = Fake(0, 300, 100, 30) { $0.background = 0xFFFF_FFFF }
        XCTAssertTrue(kinds([Fake(0, 0, 100, 100, [far]) { $0.isClipping = true }]).isEmpty)
        XCTAssertEqual(kinds([Fake(0, 0, 100, 100, [far])]), [.background])
        // a view inside itself, or almost
        var deep = Fake.label("a", 0, 0)
        for _ in 0..<150 { deep = Fake(0, 0, 100, 100, [deep]) }
        XCTAssertTrue(kinds([deep]).isEmpty)
    }

    func testAViewThatScrolledTurnedOrGrewIsWhereItIsSeen() {
        let inner = Fake(0, 500, 100, 20) { $0.background = 0xFFFF_FFFF }
        let list = Fake(0, 0, 360, 400, [inner]) {
            $0.isClipping = true
            $0.bounds.y = 450
            $0.move = Move(y: -450)
        }
        XCTAssertEqual(read([list]).scene.blocks[0].area, Area(0, 150, 300, 210))
        let turned = Fake(0, 0, 100, 20) {
            $0.background = 0xFFFF_FFFF
            $0.move = Move(a: 0, b: 1, c: -1, d: 0, x: 20, y: 0)
        }
        XCTAssertEqual(read([turned]).scene.blocks[0].area, Area(0, 0, 60, 300))
    }

    func testTheOneInFrontComesLast() {
        let front = Fake(0, 0, 100, 100) {
            $0.background = 0xFFFF_0000
            $0.level = 1
        }
        let back = Fake(0, 0, 100, 100) { $0.background = 0xFF00_FF00 }
        XCTAssertEqual(read([front, back]).scene.blocks.map(\.colour), [0xFF00_FF00, 0xFFFF_0000])
    }

    func testTheShadeOfADialogAndItsWindow() {
        let shade = Fake { $0.background = 0x8000_0000 }
        let small = Fake(0, 0, 100, 100) { $0.background = 0x8000_0000 }
        let scene = read([.label("behind", 0, 0)], windows: [[shade, small]]).scene
        XCTAssertEqual(scene.blocks.map(\.kind), [.ink, .shade, .background])
    }

    func testTheSelectedTabHasAMark() {
        final class Tab {}
        let tabs = [0.0, 100].map { x in
            Fake.button("Home", x, 0)
        }
        for tab in tabs { tab.look.likeness = ObjectIdentifier(Tab.self) }
        tabs[1].look.isChosen = true
        let bar = Fake(0, 750, 360, 50, tabs) {
            $0.role = .tabs
            $0.mark = Frame(x: 100, width: 100, height: 50)
        }
        let scene = read([bar]).scene
        XCTAssertEqual(scene.blocks.map(\.kind), [.ink, .ink, .mark])
        XCTAssertEqual(scene.blocks[2].area, Area(300, 2388, 600, 2400))
        XCTAssertTrue(scene.mayTell(400, 2300))
    }

    // MARK: - The keypads

    func testAKeypadOfTheAppsIsGreyAndTheTouchIsNotTold() {
        let keys = (0..<12).map { Fake.button("\($0 % 10)", Double($0 % 3) * 110, 300 + Double($0 / 3) * 60) }
        let scene = read([.label("Your code", 0, 0)] + keys).scene
        XCTAssertEqual(scene.blocks.filter { $0.kind == .quiet }.count, 12)
        XCTAssertEqual(scene.blocks.filter { $0.kind == .ink }.count, 1)
        XCTAssertFalse(scene.mayTell(150, 1000))
        XCTAssertTrue(scene.mayTell(150, 30))
    }

    /// With images for its digits, or with nothing but what a screen reader says.
    func testAKeypadWithNoTextIsOneToo() {
        for said in [Keypads.Label.none, .one] {
            let keys = (0..<12).map { i in
                Fake(Double(i % 3) * 110, 300 + Double(i / 3) * 60, 100, 50) {
                    $0.isTouchable = true
                    $0.said = said
                }
            }
            XCTAssertFalse(read(keys).scene.mayTell(150, 1000))
        }
    }

    func testAKeyWhoseTouchIsHeardByWhatIsAroundItIsOneToo() {
        let digits = (0..<10).map { Fake.label("\($0)", Double($0 % 3) * 110, 300 + Double($0 / 3) * 60) }
        XCTAssertFalse(read(digits).scene.mayTell(150, 930))
        XCTAssertTrue(read([.button("12 items", 0, 0), .button("Pay", 0, 100)]).scene.mayTell(100, 100))
    }

    func testTheKeyboardIsCovered() {
        let scene = read([.label("Name", 0, 600)]) { $0.cover(Area(0, 1700, 1080, 9000)) }.scene
        XCTAssertEqual(scene.blocks.last, Block(kind: .quiet, area: Area(0, 1700, 1080, 2400), colour: 0))
        XCTAssertFalse(scene.mayTell(500, 2000))
    }

    // MARK: - What the app says

    func testAPieceThatShowsStillCoversItsFields() {
        let field = Fake(0, 60, 100, 30) { $0.role = .field }
        let covered = Fake(0, 100, 100, 30, [.label("secret", 0, 0)]) { $0.choice = false }
        let inner = Fake(0, 140, 100, 30) { $0.choice = true }  // already in one
        let reader = read([role(.usual, [.label("Plans", 0, 0), field, covered, inner]) { $0.choice = true }])
        XCTAssertEqual(reader.scene.blocks.map(\.kind), [.shown(0), .quiet, .quiet])
        XCTAssertEqual(reader.pieces.count, 1)
        XCTAssertTrue(reader.pieces[0].isSteady)
        XCTAssertEqual(reader.pieces[0].seen, Area(60, 300, 660, 900))
        // to type in, or to pick, never shows
        XCTAssertEqual(kinds([role(.field) { $0.choice = true }, role(.picked) { $0.choice = true }]), [.quiet, .quiet])
    }

    func testWhatMovesOrIsTurnedCannotBeCopied() {
        let moving = Fake(0, 0, 10, 10)
        moving.isMoving = true
        XCTAssertFalse(read([role(.usual, [moving]) { $0.choice = true }]).pieces[0].isSteady)
        let large = role(.usual) {
            $0.choice = true
            $0.move.a = 1.1
        }
        XCTAssertFalse(read([large]).pieces[0].isSteady)
    }

    func testWithNoPieceLeftThereIsNothingToCopy() {
        let keys = (0..<12).map { Fake.button("\($0 % 10)", Double($0 % 3) * 110, 300 + Double($0 / 3) * 60) }
        let reader = read([Fake { $0.choice = true }] + keys)
        XCTAssertEqual(reader.scene.shown, 0)
        XCTAssertTrue(reader.pieces.isEmpty)
    }

    /// React Native may take what is inside a covered view out of it, to right after it.
    func testWhatWasLiftedOutOfACoveredViewIsCoveredToo() {
        let covered = Fake(0, 100, 200, 100) {
            $0.choice = false
            $0.mayLift = true
        }
        XCTAssertEqual(kinds([covered, .label("secret", 10, 110), .label("title", 10, 10)]), [.quiet, .ink])
        covered.look.mayLift = false
        XCTAssertEqual(kinds([covered, .label("over it", 10, 110)]), [.quiet, .ink])
    }
}
