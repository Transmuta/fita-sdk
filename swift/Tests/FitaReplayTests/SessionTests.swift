import Foundation
import XCTest

@testable import Fita
@testable import FitaReplay

final class SessionTests: XCTestCase {
    private let link = FakeLink()
    private let presses = Locked<[Double]>([])
    private let clock = Locked(0.0)

    private struct Lab {
        let session: Session
        let pace: Pace
        let room: Darkroom
    }

    /// `press`: how large the file is with each quality; `nil` when it cannot be made.
    private func lab(_ replay: JSON = wanted(1), press: @escaping @Sendable (Double) -> Int? = { _ in 3 }) -> Lab {
        let session = Session(link, ignored: ["/pin"])
        let pace = Pace()
        let (presses, clock) = (presses, clock)
        let room = Darkroom(session, pace, ticks: { clock.withLock { $0 } }) { _, _, quality in
            presses.withLock { $0.append(quality) }
            return press(quality).map { Data(repeating: 65, count: $0) }
        }
        session.visit("device0001", session: "visit0001", startedAt: Session.now(), wanted: replay)
        session.screen("/home")
        session.queue.sync {}
        return Lab(session: session, pace: pace, room: room)
    }

    private func scene(_ width: Int = 100) -> Scene {
        var scene = Scene(screen: Area(0, 0, 1080, 2400), density: 3)
        scene.add(.ink, Area(0, 0, width, 50))
        return scene
    }

    private func shoot(_ lab: Lab, _ scene: Scene, shown: [Int: Shown] = [:], turn: Int? = nil, main: Double = 1) {
        lab.room.develop(Shot(scene: scene, shown: shown, turn: turn ?? lab.session.turn.now, at: Session.now(), onMain: main))
        lab.session.queue.sync {}
        XCTAssertFalse(lab.room.isBusy)
    }

    private var frames: Int { link.sent.flatMap(\.kinds).filter { $0 == "page" || $0 == "frame" }.count }

    // MARK: - The pictures

    func testOnlyWhatChangedGoes() {
        let lab = lab()
        shoot(lab, scene())
        shoot(lab, scene())
        XCTAssertEqual(presses.withLock { $0 }, [0.10])
        shoot(lab, scene(200))
        let sum = Locked(1)
        var shown = scene()
        _ = shown.show(Area(0, 100, 50, 150))
        let pixels = [0: Shown(image: 0) { sum.withLock { $0 } }]
        shoot(lab, shown, shown: pixels)
        shoot(lab, shown, shown: pixels)
        sum.withLock { $0 = 2 }
        shoot(lab, shown, shown: pixels)
        lab.session.backgrounded()
        XCTAssertEqual(frames, 4)
        XCTAssertEqual(link.state.withLock { $0.settled }, 1)
        // the same one again, for another screen
        lab.session.screen("/cart")
        shoot(lab, shown, shown: pixels)
        lab.session.backgrounded()
        XCTAssertEqual(link.sent.last?.kinds, ["size", "page", "nav"])
        XCTAssertTrue(link.sent.last?.text.contains("data:image/jpeg;base64,QUFB") ?? false)
        XCTAssertEqual(link.sent.last?.events.first?["data"]?["width"]?.number, 360)
    }

    func testAPictureThatDoesNotFitTriesOnceMoreAndThenDoesNotGo() {
        shoot(lab { $0 > 0.05 ? 200_000 : 100 }, scene())
        XCTAssertEqual(presses.withLock { $0 }, [0.10, 0.03])
        presses.withLock { $0 = [] }
        let large = lab { _ in 200_000 }
        shoot(large, scene())
        XCTAssertTrue(large.session.recorder.isBlank)
        XCTAssertEqual(presses.withLock { $0.count }, 2)
        let broken = lab { _ in nil }
        shoot(broken, scene())
        XCTAssertTrue(broken.session.recorder.isBlank)
    }

    /// Late, it may be of a screen that is not recorded: before it is made, or while it is.
    func testAPictureOfTheScreenBeforeIsThrownAway() {
        let late = lab()
        let turn = late.session.turn.now
        late.session.screen("/pin")
        shoot(late, scene(), turn: turn)
        XCTAssertTrue(presses.withLock { $0.isEmpty })

        let itself = Locked<Session?>(nil)
        let during = lab { _ in
            itself.withLock { $0 }?.turn.next()
            return 3
        }
        itself.withLock { $0 = during.session }
        shoot(during, scene())
        XCTAssertTrue(during.session.recorder.isBlank)
        itself.withLock { $0 = nil }
    }

    /// All that it took counts: also what others spent for it.
    func testItStopsWhenItWeighsTooMuch() {
        let lab = lab()
        for i in 0..<10 {
            link.meter.add(400)
            shoot(lab, scene(100 + i))
        }
        XCTAssertFalse(lab.session.recorder.isRecording)
        XCTAssertEqual(link.state.withLock { $0.warnings.first }, "weight")
        XCTAssertEqual(link.saved()?["mode"]?.string, "none")
    }

    // MARK: - What the SDK says

    func testTheLastErrorIsInTheQueueWhenItReturns() {
        let lab = lab(wanted(0, 1))
        shoot(lab, scene())
        lab.session.error("boom", where: "", isLast: false)
        lab.session.queue.sync {}
        XCTAssertEqual(link.sent.last?.kinds.last, "error")
        XCTAssertEqual(link.state.withLock { $0.settled }, 0)
        lab.session.error("the last", where: "", isLast: true)
        XCTAssertEqual(link.sent.last?.kinds, ["error"])
        XCTAssertEqual(link.state.withLock { $0.settled }, 1)
    }

    func testWithoutConsentAPictureOnItsWayIsThrownAway() {
        let lab = lab()
        let turn = lab.session.turn.now
        lab.session.visit(nil, session: "", startedAt: 0, wanted: .object([]))
        XCTAssertFalse(lab.session.recorder.isRecording)
        shoot(lab, scene(), turn: turn)
        lab.session.backgrounded()
        XCTAssertTrue(link.sent.isEmpty)
    }

    func testAChunkClosesByItselfWhenItsTimeIsUp() {
        let meter = Meter()
        meter.add(1)
        let session = lab().session
        // one that began ten seconds ago
        session.recorder.frame("data:image/jpeg;base64,AAAA", 360, 780, Session.now() - Recorder.chunk + 50)
        XCTAssertTrue(link.sent.isEmpty)
        session.recorder.tick(Session.now())
        XCTAssertTrue(eventually { !self.link.sent.isEmpty })
    }

    func testTheCameraIsToldWhenToLookAndWhenToClose() {
        let looks = Locked(0)
        let closed = Locked(0)
        let camera = Session.Camera(look: { looks.withLock { $0 += 1 } }, close: { closed.withLock { $0 += 1 } })
        let ended = Locked(0)
        let session = Session(link, ignored: []) { _ in ended.withLock { $0 += 1 } }
        session.use(camera)
        session.visit("device0001", session: "visit0001", startedAt: Session.now(), wanted: wanted(1))
        session.screen("/home")
        session.queue.sync {}
        XCTAssertEqual(looks.withLock { $0 }, 3)
        session.closed()
        XCTAssertEqual(closed.withLock { $0 }, 1)
        XCTAssertEqual(ended.withLock { $0 }, 1)
        session.use(camera)  // one that comes after
        XCTAssertEqual(closed.withLock { $0 }, 2)
    }
}

/// What the app calls. `FitaReplay` is one for the whole process.
final class InstallTests: XCTestCase {
    private let link = FakeLink()

    override func setUp() { FitaReplay.reset() }
    override func tearDown() { FitaReplay.reset() }

    private func install(_ isTaken: Bool = true, _ watched: Locked<Int> = Locked(0)) -> Bool {
        let link = link
        return FitaReplay.install(
            through: { make in
                if isTaken { _ = make(link) }
                return isTaken
            }, watch: { _ in watched.withLock { $0 += 1 } })
    }

    func testItIsInstalledOnceAndGoesOffForGood() {
        let watched = Locked(0)
        XCTAssertFalse(install(false, watched))  // before `Fita.start`
        XCTAssertTrue(install(true, watched))
        XCTAssertTrue(install(true, watched))
        XCTAssertEqual(watched.withLock { $0 }, 1)
        FitaReplay.off()
        XCTAssertFalse(install(true, watched))
        XCTAssertEqual(watched.withLock { $0 }, 1)
    }

    /// `Fita.close` ends it, and a new `Fita.start` may begin again.
    func testItCanBeInstalledAgainAfterTheSdkCloses() {
        let link = link
        var session: (any ReplayListener)?
        _ = FitaReplay.install(
            through: { make in
                session = make(link)
                return true
            }, watch: { _ in })
        session?.closed()
        let watched = Locked(0)
        XCTAssertTrue(install(true, watched))
        XCTAssertEqual(watched.withLock { $0 }, 1)
    }

    func testTheScreensTheAppIgnoresAreNotRecorded() {
        FitaReplay.ignoreScreens("/pin", "/account/*")
        let recorded = Locked<Session?>(nil)
        let link = link
        _ = FitaReplay.install(
            through: { make in
                _ = make(link)
                return true
            }, watch: { session in recorded.withLock { $0 = session } })
        let session = recorded.withLock { $0 }
        session?.visit("device0001", session: "visit0001", startedAt: Session.now(), wanted: wanted(1))
        session?.screen("/account/card")
        session?.queue.sync {}
        XCTAssertEqual(session?.recorder.isOn(Session.now()), false)
        XCTAssertEqual(session?.recorder.isRecording, true)
    }

    #if !os(iOS)
    func testOutsideIOSItDoesNothing() { XCTAssertFalse(FitaReplay.install()) }
    #endif
}
