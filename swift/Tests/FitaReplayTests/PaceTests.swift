import XCTest

@testable import FitaReplay

final class PaceTests: XCTestCase {
    /// Takes pictures one after the other, as soon as each may be. How many ms there were between them, in the mean.
    @discardableResult
    private func run(_ pace: Pace, _ count: Int = 40, main: Double, work: Double, other: Double = 0, from: Double = 0) -> Double {
        var now = from
        for _ in 0..<count {
            pace.took(main: main, work: work, other: other, at: now)
            now += pace.wait(since: now, at: now)
        }
        return (now - from) / Double(count)
    }

    func testItSlowsDownWithWhatItCosts() {
        XCTAssertEqual(run(Pace(), main: 2, work: 12), 1000, accuracy: 1)
        // 4 points of one core at most, whoever spends them
        XCTAssertEqual(run(Pace(), main: 2, work: 58), 1500, accuracy: 60)
        XCTAssertEqual(run(Pace(), main: 2, work: 12, other: 46), 1500, accuracy: 60)
        // and less of the main thread
        XCTAssertEqual(run(Pace(), main: 12, work: 10), 3000, accuracy: 100)
        XCTAssertEqual(run(Pace(), main: 90, work: 10), Pace.slowest, accuracy: 200)
    }

    func testWorkThatMadeNoPictureCountsToo() {
        let pace = Pace()
        pace.spent(main: 8, at: 0)
        XCTAssertEqual(pace.wait(since: 0, at: 0), 2000, accuracy: 1)
        XCTAssertEqual(pace.wait(since: 0, at: 1500), 500, accuracy: 1)
        XCTAssertEqual(pace.wait(since: 0, at: 9000), 0)
    }

    func testItWaitsMoreWithTheBatterySaverAndStopsWhenHot() {
        let pace = Pace()
        pace.device(isCalm: true, isHot: false)
        XCTAssertEqual(pace.wait(since: 0, at: 0), 3000)
        XCTAssertFalse(pace.isPaused)
        pace.device(isCalm: false, isHot: true)
        XCTAssertTrue(pace.isPaused)
        pace.device(isCalm: false, isHot: false)
        XCTAssertEqual(pace.wait(since: 0, at: 0), 1000)
    }

    func testItStopsWhenItIsTooMuch() {
        for (main, work, other) in [(40.0, 40.0, 0.0), (1, 300, 0), (1, 20, 300)] {
            let pace = Pace()
            run(pace, 4, main: main, work: work, other: other)
            XCTAssertFalse(pace.isOver)
            run(pace, 20, main: main, work: work, other: other)
            XCTAssertTrue(pace.isOver)
        }
        let heavy = Pace()
        run(heavy, main: 12, work: 40)
        XCTAssertFalse(heavy.isOver)
        XCTAssertFalse(heavy.isLight)
    }

    func testAHiccupDoesNotLoseTheTouchesAfterIt() {
        let pace = Pace()
        run(pace, 5, main: 3, work: 20)
        for _ in 0..<2 { pace.took(main: 5000, work: 20, other: 0, at: 60_000) }
        XCTAssertTrue(pace.isLight)
        // three of the last five are no hiccup
        pace.took(main: 50, work: 20, other: 0, at: 60_000)
        XCTAssertFalse(pace.isLight)
        run(pace, 3, main: 3, work: 20, from: 90_000)
        XCTAssertTrue(pace.isLight)
    }

    func testTheTouchesOfTheFirstScreenAreNotLost() {
        let pace = Pace()
        run(pace, 3, main: 30, work: 20)  // with the code still cold; the first one does not count
        XCTAssertTrue(pace.isLight)
        run(pace, 1, main: 30, work: 20, from: 30_000)
        XCTAssertFalse(pace.isLight)
    }

    func testTheFirstPictureAndAHiccupSayLittle() {
        let cold = Pace()
        cold.took(main: 300, work: 900, other: 0, at: 0)
        XCTAssertFalse(cold.isOver)
        XCTAssertTrue(cold.isLight)
        let hiccup = Pace()
        run(hiccup, 5, main: 3, work: 20)
        for long in [200.0, 5000] {
            hiccup.took(main: long, work: long, other: 0, at: 60_000)
            XCTAssertLessThanOrEqual(hiccup.wait(since: 60_000, at: 60_000), Pace.slowest)
            for _ in 0..<6 {
                XCTAssertFalse(hiccup.isOver)
                run(hiccup, 1, main: 3, work: 20, from: 70_000)
            }
        }
    }
}
