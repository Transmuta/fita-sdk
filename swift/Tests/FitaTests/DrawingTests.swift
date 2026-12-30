import FitaCrash
import Foundation
import XCTest

@testable import Fita

/// The app's start and the screens, from what UIKit says to the times that go (`docs/new-language.md`, "The app's
/// start"). The times are in milliseconds from the birth of the process.
final class DrawingTests: XCTestCase {
    private final class Controller {}

    private func born(prewarmed: Bool = false, at born: Double? = 0) -> Launch { Launch(prewarmed: prewarmed, born: born) }

    /// Two frames, the second at that time.
    private func frames(_ drawing: inout Drawing, _ now: Double) -> [Drawing.Measured] {
        XCTAssertEqual(drawing.frame(at: now - 16), [], "the first frame puts it on the screen")
        return drawing.frame(at: now)
    }

    private func start(_ kind: AppStart.Kind, _ from: Double, _ ms: Double) -> [Drawing.Measured] {
        [.start(.init(kind: kind, from: from, ms: ms))]
    }

    private func screen(_ name: String, _ from: Double, _ ms: Double) -> Drawing.Measured {
        .screen(.init(name: name, from: from, ms: ms))
    }

    /// An app opened by the person, on the screen at 500.
    private func opened(_ launch: Launch? = nil) -> Drawing {
        var drawing = Drawing(launch ?? born())
        let root = Controller()
        drawing.launched(at: 300)
        drawing.loaded(ObjectIdentifier(root), .screen, at: 310)
        drawing.willAppear(ObjectIdentifier(root), .screen, at: 320)
        drawing.foreground(at: 330)
        XCTAssertNil(drawing.didAppear(ObjectIdentifier(root), name: "root"))
        _ = drawing.frame(at: 484)
        _ = drawing.frame(at: 500)
        return drawing
    }

    // MARK: - The start

    func testAColdStartGoesFromTheBirthToTheSecondFrame() {
        var drawing = Drawing(born(at: 100))
        let root = Controller()
        drawing.launched(at: 300)
        XCTAssertFalse(drawing.isWaiting, "an empty window is not content")
        XCTAssertEqual(drawing.frame(at: 310), [])
        drawing.willAppear(ObjectIdentifier(root), nil, at: 320)
        XCTAssertTrue(drawing.isWaiting)
        // an app with scenes and one without them say it in different ways, and more than once
        drawing.foreground(at: 330)
        drawing.foreground(at: 340)
        XCTAssertEqual(frames(&drawing, 900), start(.cold, 100, 800))
        XCTAssertFalse(drawing.isWaiting)
        // once per process, and coming back from the control center is no start
        drawing.foreground(at: 5000)
        XCTAssertFalse(drawing.isWaiting)
        XCTAssertEqual(frames(&drawing, 5032), [])
    }

    func testTheWindowWasUpBeforeTheSDK() {
        var drawing = Drawing(born())
        let root = Controller()
        drawing.launched(at: 300)
        drawing.foreground(at: 330)
        XCTAssertNil(drawing.didAppear(ObjectIdentifier(root), name: "root"))
        XCTAssertEqual(frames(&drawing, 700), start(.cold, 0, 700))
    }

    /// iOS may say the foreground first: with the launch still going on, nothing was drawn.
    func testTheForegroundCameBeforeTheEndOfTheLaunch() {
        func turnedOn(launched: Double?, prewarmed: Bool = false) -> Drawing {
            Drawing(Launch(prewarmed: prewarmed, born: 100, launched: launched, foreground: 250))
        }
        var drawing = turnedOn(launched: nil)
        XCTAssertTrue(drawing.isWaiting)
        drawing.launched(at: 300)
        drawing.foreground(at: 330)
        XCTAssertEqual(frames(&drawing, 700), start(.cold, 100, 600))
        var late = turnedOn(launched: 240)
        XCTAssertEqual(frames(&late, 700), [], "the launch was over")
        var ahead = turnedOn(launched: nil, prewarmed: true)
        XCTAssertEqual(frames(&ahead, 700), [], "prewarmed")
        ahead.background()
        ahead.foreground(at: 5000)
        XCTAssertEqual(frames(&ahead, 5100), start(.warm, 5000, 100), "and, back from the background, it has a warm one")
    }

    func testAProcessBornForSomethingElseHasNoColdStart() {
        let cases: [(String, Launch, Double, Double)] = [
            ("prewarmed", born(prewarmed: true), 330, 700), ("nobody knows when it was born", born(at: nil), 330, 700),
            ("a silent push, and opened later", born(), 2301, 2700), ("more than 60 s", born(), 330, 60_001),
            ("before it was born", born(at: 800), 330, 700),
        ]
        for (name, launch, foreground, drawn) in cases {
            var drawing = Drawing(launch)
            let root = Controller()
            drawing.launched(at: 300)
            drawing.launched(at: 2000)
            drawing.willAppear(ObjectIdentifier(root), nil, at: 320)
            drawing.foreground(at: foreground)
            XCTAssertEqual(frames(&drawing, drawn), [], name)
            // it has been drawn: the next ones are warm
            drawing.background()
            drawing.foreground(at: 100_000)
            XCTAssertEqual(frames(&drawing, 100_150), start(.warm, 100_000, 150), name)
        }
    }

    func testLeavingBeforeTheFirstDrawingIsNoStart() {
        var drawing = Drawing(born())
        let root = Controller()
        drawing.launched(at: 300)
        drawing.willAppear(ObjectIdentifier(root), nil, at: 320)
        drawing.foreground(at: 330)
        drawing.background()
        // back, and only now drawn for the first time
        drawing.foreground(at: 9000)
        XCTAssertEqual(frames(&drawing, 9100), [])
        drawing.background()
        drawing.foreground(at: 20_000)
        XCTAssertEqual(frames(&drawing, 20_100), start(.warm, 20_000, 100))
    }

    func testAWarmStart() {
        var drawing = opened()
        drawing.background()
        drawing.foreground(at: 1000)
        drawing.foreground(at: 1010)
        XCTAssertEqual(frames(&drawing, 1200), start(.warm, 1000, 200))
        drawing.background()
        drawing.foreground(at: 2000)
        XCTAssertEqual(frames(&drawing, 12_001), [], "more than 10 s")
        drawing.background()
        drawing.foreground(at: 20_000)
        drawing.background()
        XCTAssertEqual(frames(&drawing, 20_100), [], "left before the end")
    }

    /// Whether something was already drawn cannot be known: no cold start, and the warm ones as always.
    func testTheSDKTurnedOnLate() {
        var launch = born()
        launch.launched = 300
        launch.foreground = 330
        var drawing = Drawing(launch)
        XCTAssertTrue(drawing.isWaiting)
        XCTAssertEqual(frames(&drawing, 5000), [])
        drawing.background()
        drawing.foreground(at: 9000)
        XCTAssertEqual(frames(&drawing, 9100), start(.warm, 9000, 100))

        // and in the background
        launch.inBackground = true
        drawing = Drawing(launch)
        drawing.foreground(at: 9000)
        XCTAssertEqual(frames(&drawing, 9100), [])
    }

    func testTheClockOfTheTimesAndTheLaunchOutsideIOS() {
        let before = fita_ticks()
        Thread.sleep(forTimeInterval: 0.02)
        XCTAssertGreaterThanOrEqual(fita_ticks() - before, 20)
        #if !canImport(UIKit)
        let launch = Launch.current()
        XCTAssertNil(launch.born)
        XCTAssertNil(launch.launched)
        XCTAssertNil(launch.foreground)
        XCTAssertFalse(launch.prewarmed || launch.inBackground)
        #endif
    }

    // MARK: - The screens

    func testAScreenGoesFromItsLoadingToTheSecondFrame() {
        var drawing = opened()
        let checkout = Controller()
        let id = ObjectIdentifier(checkout)
        drawing.loaded(id, .screen, at: 1000)
        drawing.willAppear(id, .screen, at: 1300)
        XCTAssertEqual(frames(&drawing, 1340), [], "nobody got there yet: the transition can still be given up")
        XCTAssertFalse(drawing.isWaiting, "no more frames than needed")
        XCTAssertEqual(drawing.didAppear(id, name: "checkout"), screen("checkout", 1000, 340))

        // without an animation, the person is there before the drawing
        drawing.didDisappear(id)
        drawing.willAppear(id, .screen, at: 2000)
        XCTAssertNil(drawing.didAppear(id, name: "checkout"))
        XCTAssertEqual(frames(&drawing, 2032), [screen("checkout", 2000, 32)])
    }

    func testAScreenLoadedAheadBeginsWhenItIsAboutToAppear() {
        var drawing = opened()
        let tab = Controller()
        let id = ObjectIdentifier(tab)
        drawing.loaded(id, .screen, at: 1000)
        XCTAssertEqual(frames(&drawing, 1032), [])
        XCTAssertFalse(drawing.isWaiting)
        drawing.willAppear(id, .screen, at: 8000)
        XCTAssertNil(drawing.didAppear(id, name: "tab"))
        XCTAssertEqual(frames(&drawing, 8040), [screen("tab", 8000, 40)])
    }

    func testWhatIsNotATimeOfAScreen() {
        // the first one belongs to the start
        var drawing = Drawing(born())
        let root = Controller()
        drawing.launched(at: 300)
        drawing.loaded(ObjectIdentifier(root), .screen, at: 310)
        drawing.willAppear(ObjectIdentifier(root), .screen, at: 320)
        drawing.foreground(at: 330)
        XCTAssertNil(drawing.didAppear(ObjectIdentifier(root), name: "root"))
        XCTAssertEqual(frames(&drawing, 700), start(.cold, 0, 700))

        // a swipe back that the person gave up on: this one never left, and the other never got there
        let previous = Controller()
        drawing.willAppear(ObjectIdentifier(previous), .screen, at: 1000)
        XCTAssertEqual(frames(&drawing, 1032), [])
        drawing.didDisappear(ObjectIdentifier(previous))
        drawing.willAppear(ObjectIdentifier(root), .screen, at: 1500)
        XCTAssertFalse(drawing.isWaiting)
        XCTAssertNil(drawing.didAppear(ObjectIdentifier(root), name: "root"))

        // more than 10 s, left in the middle, one that groups others, and one that appears without a warning
        let other = Controller()
        let id = ObjectIdentifier(other)
        drawing.loaded(id, .screen, at: 2000)
        drawing.willAppear(id, .screen, at: 2100)
        XCTAssertNil(drawing.didAppear(id, name: "slow"))
        XCTAssertEqual(frames(&drawing, 12_001), [])
        drawing.didDisappear(id)
        drawing.willAppear(id, .screen, at: 13_000)
        drawing.background()
        XCTAssertNil(drawing.didAppear(id, name: "left"))
        XCTAssertFalse(drawing.isWaiting)
        drawing.didDisappear(id)
        drawing.loaded(id, nil, at: 14_000)
        drawing.willAppear(id, nil, at: 14_000)
        XCTAssertNil(drawing.didAppear(id, name: nil))
        XCTAssertFalse(drawing.isWaiting)
        drawing.didDisappear(id)
        drawing.loaded(id, .screen, at: 15_000)
        XCTAssertNil(drawing.didAppear(id, name: "sudden"))
        XCTAssertFalse(drawing.isWaiting)
    }

    func testAControllerAtTheAddressOfAnotherIsNew() {
        var drawing = opened()
        let id = ObjectIdentifier(self)
        drawing.willAppear(id, .screen, at: 1000)
        XCTAssertNil(drawing.didAppear(id, name: "gone"))
        XCTAssertEqual(frames(&drawing, 1032).count, 1)
        // freed without saying that it disappeared, and its address used again
        drawing.loaded(id, .screen, at: 2000)
        drawing.willAppear(id, .screen, at: 2010)
        XCTAssertNil(drawing.didAppear(id, name: "new"))
        XCTAssertEqual(frames(&drawing, 2050), [screen("new", 2000, 50)])
    }

    func testASwiftUIScreenIsNamedByWhatAppearsInIt() {
        var drawing = opened()
        let (outer, inner) = (Controller(), Controller())
        drawing.named("by hand")
        drawing.loaded(ObjectIdentifier(outer), .host, at: 1000)
        drawing.named("too early")
        drawing.willAppear(ObjectIdentifier(outer), .host, at: 1010)
        drawing.willAppear(ObjectIdentifier(inner), .host, at: 1020)
        drawing.named("checkout")
        XCTAssertNil(drawing.didAppear(ObjectIdentifier(inner), name: nil))
        XCTAssertNil(drawing.didAppear(ObjectIdentifier(outer), name: nil))
        XCTAssertEqual(frames(&drawing, 1060), [screen("checkout", 1000, 60)], "the one without a name has no time")
        XCTAssertFalse(drawing.isWaiting)

        // a controller of the app's own already has a name
        drawing.willAppear(ObjectIdentifier(self), .screen, at: 2000)
        drawing.named("another")
        XCTAssertNil(drawing.didAppear(ObjectIdentifier(self), name: "own"))
        XCTAssertEqual(frames(&drawing, 2032), [screen("own", 2000, 32)])
    }
}
