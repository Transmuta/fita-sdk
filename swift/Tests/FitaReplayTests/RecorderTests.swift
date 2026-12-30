import Foundation
import XCTest

@testable import Fita
@testable import FitaReplay

final class RecorderTests: XCTestCase {
    private let t: Int64 = 1_798_459_200_000
    private let a = "data:image/jpeg;base64,AAAA"
    private let b = "data:image/jpeg;base64,BBBB"
    private let link = FakeLink()
    private let alarms = Locked<[Int64]>([])
    private lazy var recorder = make()

    private func make() -> Recorder {
        let alarms = alarms
        return Recorder(link, ignored: ScreenPattern.all(["/pin", "/account/*"])) { ms in alarms.withLock { $0.append(ms) } }
    }

    private func begin(_ sample: Double, _ onError: Double = 0) {
        recorder.visit("device0001", session: "visit0001", startedAt: t, wanted: wanted(sample, onError), draw: 0.5)
    }

    private func frame(_ picture: String, _ after: Int) { recorder.frame(picture, 360, 780, t + Int64(after)) }
    private func touch(_ x: Int, _ y: Int, _ after: Int) {
        recorder.touch(Place(x: x, y: y, width: 360, height: 780), t + Int64(after))
    }

    // MARK: - The contract

    func testContractSettings() throws {
        var cases = 0
        for item in try contract()["settings"]?["cases"]?.array ?? [] {
            // off in the code: nothing even begins
            if let code = item["code"], code != .object([]) { continue }
            cases += 1
            let name = item["name"]?.string ?? ""
            let link = FakeLink()
            let recorder = Recorder(link, ignored: []) { _ in }
            let replay = item["replay"] ?? .null
            let expected = item["expected"].flatMap { $0 == .null ? nil : $0 }
            let visitor = item["consent"]?.bool == true ? "device0001" : nil
            recorder.visit(visitor, session: "visit0001", startedAt: t, wanted: replay, draw: 0)
            recorder.screen("/home", t)
            XCTAssertEqual(recorder.isOn(t), expected != nil, name)
            if let expected {
                let wanted = try XCTUnwrap(Wanted(replay))
                XCTAssertEqual(wanted.sampleRate, expected["sample_rate"]?.number, name)
                XCTAssertEqual(wanted.onError, expected["on_error"]?.number, name)
            } else {
                recorder.frame(a, 360, 780, t)
                recorder.error("e", where: "", t)
                XCTAssertTrue(link.sent.isEmpty && recorder.waiting == 0, name)
            }
        }
        XCTAssertEqual(cases, 5)
    }

    func testContractScreens() throws {
        let cases = try contract()["screens"]?["cases"]?.array ?? []
        XCTAssertGreaterThan(cases.count, 3)
        for item in cases {
            let replay = wanted(1, 0, ["screens", "ignore_screens"].compactMap { name in item[name].map { (name, $0) } })
            XCTAssertEqual(Wanted(replay)?.has(item["screen"]?.string ?? ""), item["recorded"]?.bool, item.text)
        }
    }

    /// The first two examples of the contract, byte by byte: only the picture is not in them. They are Android's.
    func testContractChunks() throws {
        let examples = try contract()["chunks"]?["examples"]?.array ?? []
        let link = FakeLink(os: "Android")
        let recorder = Recorder(link, ignored: []) { _ in }
        recorder.visit("device0001", session: "visit0001", startedAt: t, wanted: wanted(1), draw: 0.5)
        recorder.screen("/order/:id", t)
        recorder.frame("{{webp_a}}", 360, 780, t)
        recorder.frame("{{webp_b}}", 360, 780, t + 1000)
        recorder.touch(Place(x: 180, y: 390, width: 360, height: 780), t + 1500)
        recorder.frame("{{webp_a}}", 360, 780, t + 11_000)
        recorder.error("IllegalStateException: cart is empty", where: "CartViewModel.kt:42", t + 12_500)
        XCTAssertEqual(link.sent.count, 2)
        XCTAssertGreaterThan(examples.count, 1)
        for (mine, example) in zip(link.sent, examples) { XCTAssertEqual(mine.text, example["body"]?.text) }
    }

    func testContractEvents() throws {
        guard case .object(let events) = try XCTUnwrap(try contract()["events"]) else { return XCTFail("no events") }
        let place = Place(x: 180, y: 390, width: 360, height: 780)
        let mine: [String: Event] = [
            "size": .size(t, 360, 780), "snapshot": .snapshot(t + 1, "{{webp_a}}"), "frame": .frame(t + 1000, "{{webp_b}}"),
            "screen": .screen(t + 2, "/order/:id"), "touch": .touch(t + 1500, place, times: 1),
            "repeated_touch": .touch(t + 1900, place, times: 4),
            "error": .error(t + 2500, "IllegalStateException: cart is empty", where: "CartViewModel.kt:42"),
        ]
        XCTAssertEqual(Set(events.map(\.0)), Set(mine.keys))
        for (name, event) in events { XCTAssertEqual(mine[name]?.json.text, event.text, name) }
    }

    // MARK: - The chunks

    func testEachScreenIsAViewWithItsOwnPage() {
        begin(1)
        recorder.screen("/home", t)
        frame(a, 0)
        recorder.screen("/home", t + 100)  // the same one
        XCTAssertFalse(recorder.isBlank)
        recorder.screen("/cart", t + 2000)
        XCTAssertTrue(recorder.isBlank)
        frame(a, 2100)
        recorder.close()
        XCTAssertEqual(link.paths, ["0 0 /home", "1 1 /cart"])
        for chunk in link.sent { XCTAssertEqual(chunk.kinds, ["size", "page", "nav"]) }
    }

    func testTheScreenAndTheTouchesMayComeBeforeThePicture() {
        recorder.screen("/home", t)
        begin(1)
        touch(10, 10, 50)
        for i in 0..<40 { touch(200, i * 100, 60) }
        frame(a, 100)
        recorder.close()
        let moments = link.sent[0].events.map(\.moment)
        XCTAssertEqual(moments.count, 3 + 20)
        XCTAssertEqual(moments, moments.sorted())
    }

    func testAChunkClosesByTimeBySizeAndByHowManyPictures() {
        begin(1)
        recorder.screen("/home", t)
        frame(a, 0)
        XCTAssertEqual(alarms.withLock { $0 }, [10_000])
        recorder.tick(t + 4000)
        XCTAssertEqual(alarms.withLock { $0 }, [10_000, 6000])
        XCTAssertTrue(link.sent.isEmpty)
        recorder.tick(t + 10_000)
        XCTAssertEqual(link.sent.count, 1)
        recorder.tick(t + 20_000)  // nothing open: a screen that stands still makes no chunk
        XCTAssertEqual(link.sent.count, 1)
        frame(String(repeating: "A", count: 180_000), 21_000)
        XCTAssertEqual(link.sent.count, 2)
        for i in 0..<60 { frame(a, 22_000 + i) }
        XCTAssertEqual(link.sent.count, 3)
        XCTAssertEqual(link.sent[2].events.count, 60)
        // the queue may be late: the next picture closes it too
        frame(a, 30_000)
        frame(b, 41_000)
        XCTAssertEqual(link.sent.count, 4)
    }

    func testATurnedDeviceHasANewPageInANewChunk() {
        for mode in [(1.0, 0.0), (0, 1)] {
            recorder.visit("device0001", session: "visit\(mode)", startedAt: t, wanted: wanted(mode.0, mode.1), draw: 0.5)
            recorder.screen("/home\(mode)", t)
            frame(a, 0)
            recorder.frame(b, 780, 360, t + 1000)
            recorder.error("e", where: "", t + 1100)
            XCTAssertEqual(link.sent.last?.kinds, ["size", "page", "error"])
            XCTAssertEqual(link.sent.last?["view"], link.sent.first?["view"])
            link.state.withLock { $0.sent = [] }
        }
    }

    func testTheThirdTouchInTheSamePlaceWithinASecondIsRage() {
        begin(1)
        recorder.screen("/home", t)
        frame(a, 0)
        touch(100, 100, 100)
        touch(110, 110, 300)
        touch(300, 700, 400)  // elsewhere
        touch(100, 105, 500)
        touch(100, 100, 3000)
        touch(100, 100, 3900)
        touch(100, 100, 4800)  // never three within a second
        recorder.close()
        XCTAssertEqual(
            link.sent[0].kinds, ["size", "page", "nav", "click", "click", "click", "rage", "click", "click", "click"])
    }

    // MARK: - What may not go

    /// Neither the picture nor the touch of a screen that is not recorded, nor what was near it, may go.
    func testAScreenNeverRecordedLeavesNothingAndCountsAsAView() {
        begin(1, 1)
        recorder.screen("/home", t)
        frame(a, 0)
        frame(b, 5000)
        touch(1, 1, 5100)
        recorder.screen("/pin", t + 5500)  // the last picture may already be of it
        XCTAssertEqual(link.sent[0].kinds, ["size", "page", "nav"])
        XCTAssertFalse(recorder.isOn(t + 6000))
        XCTAssertTrue(recorder.isRecording)
        frame(b, 6000)
        touch(5, 5, 6000)
        recorder.error("e", where: "", t + 6100)
        recorder.screen("/account/card", t + 7000)
        recorder.screen("/done", t + 9000)
        XCTAssertFalse(recorder.isOn(t + 9500))  // still near the other one
        frame(b, 9500)
        frame(b, 10_100)
        recorder.close()
        XCTAssertEqual(link.paths, ["0 0 /home", "1 3 /done"])
    }

    func testAScreenThatOnlyFlashedBeforeOneNeverRecordedLeavesNothing() {
        begin(1)
        recorder.screen("/home", t)
        frame(a, 0)
        recorder.screen("/pin", t + 300)
        XCTAssertTrue(link.sent.isEmpty)
    }

    /// Not drawn, it keeps the last minute and nothing leaves until an error.
    func testTheLastMinuteWaitsForAnError() {
        begin(0, 1)
        recorder.screen("/home", t)
        for i in 0..<120 { frame(i % 2 == 0 ? a : b, i * 1000) }
        XCTAssertTrue(link.sent.isEmpty)
        XCTAssertLessThanOrEqual(recorder.waiting, 8)
        recorder.error("boom", where: "Cart.swift:7", t + 120_500)
        XCTAssertGreaterThanOrEqual(link.sent.count, 6)
        XCTAssertGreaterThanOrEqual(link.sent[0].events[0].moment, t + 50_000, "nothing older than the minute")
        XCTAssertEqual(Array(link.sent[0].kinds.prefix(3)), ["size", "page", "nav"])
        XCTAssertEqual(link.sent.last?.kinds.last, "error")
        XCTAssertEqual(link.sent.map { $0["seq"]?.number }, (0..<link.sent.count).map(Double.init))
        let before = link.sent.count
        frame(a, 121_000)  // from here on it goes as it happens
        recorder.close()
        XCTAssertEqual(link.sent.count, before + 1)
    }

    func testTheOneThatWaitsAlsoHasALimitOfMemory() {
        begin(0, 1)
        recorder.screen("/home", t)
        let big = String(repeating: "A", count: 180_000)
        for i in 0..<30 { frame(big, i * 1000) }
        XCTAssertLessThanOrEqual(recorder.waiting, 4)
    }

    func testWithoutConsentNothingStays() {
        begin(0, 1)
        recorder.screen("/home", t)
        frame(a, 0)
        recorder.close()
        XCTAssertEqual(recorder.waiting, 1)
        recorder.visit(nil, session: "", startedAt: 0, wanted: .object([]), draw: 0)
        XCTAssertEqual(recorder.waiting, 0)
        recorder.error("e", where: "", t + 1)
        recorder.close()
        XCTAssertTrue(link.sent.isEmpty)
        XCTAssertFalse(recorder.isOn(t))
    }

    // MARK: - The visit

    func testTheDrawIsOncePerVisitAndAlsoHoldsAfterTheAppReopens() {
        recorder.visit("device0001", session: "visit0001", startedAt: t, wanted: wanted(0.4), draw: 0.5)
        recorder.screen("/home", t)
        XCTAssertFalse(recorder.isOn(t))
        // the change is for the next visit
        recorder.visit("device0001", session: "visit0001", startedAt: t, wanted: wanted(1, 1), draw: 0)
        XCTAssertFalse(recorder.isOn(t))
        recorder.visit("device0001", session: "visit0002", startedAt: t, wanted: wanted(1, 1), draw: 0)
        XCTAssertTrue(recorder.isOn(t))
        frame(a, 0)
        recorder.close()

        let again = make()
        again.visit("device0001", session: "visit0002", startedAt: t, wanted: wanted(0.1), draw: 0.99)
        again.screen("/cart", t + 60_000)
        XCTAssertTrue(again.isOn(t + 60_000))
        again.frame(a, 360, 780, t + 60_000)
        again.close()
        XCTAssertEqual(link.paths, ["0 0 /home", "1 1 /cart"])
    }

    func testOnErrorIsDrawnAmongTheOnesThatWereNot() {
        recorder.screen("/home", t)
        recorder.visit("device0001", session: "visit0001", startedAt: t, wanted: wanted(0.5, 0.5), draw: 0.8)  // 0.6 of the other half
        XCTAssertFalse(recorder.isOn(t))
        recorder.visit("device0001", session: "visit0002", startedAt: t, wanted: wanted(0.5, 0.5), draw: 0.7)  // 0.4 of it
        XCTAssertTrue(recorder.isOn(t))
    }

    func testItStopsAtAnHourAtTooManyChunksAndWhenToldTo() {
        begin(1)
        recorder.screen("/home", t)
        for i in 0..<50 {
            frame(a, i * 100)
            recorder.close()
        }
        XCTAssertEqual(link.sent.count, 28)  // in one minute
        frame(b, 70_000)
        recorder.close()
        XCTAssertEqual(link.sent[28].kinds, ["size", "page", "nav"])  // the page may have been lost
        XCTAssertFalse(recorder.isOn(t + 3_600_000))
        recorder.stop()
        XCTAssertFalse(recorder.isOn(t + 5000))
        XCTAssertEqual(link.saved()?["mode"]?.string, "none")

        for (visit, saved) in [
            ("visit0002", #""seq":2000,"view":3,"mode":"all""#), ("visit0003", #""seq":"x","view":null,"mode":"other""#),
        ] {
            link.save(JSON.parse(#"{"session":"\#(visit)",\#(saved)}"#) ?? .null)
            recorder.visit("device0001", session: visit, startedAt: t, wanted: wanted(1), draw: 0)
            XCTAssertFalse(recorder.isOn(t), visit)
        }
    }

    func testATouchAfterALostChunkWaitsForTheNextPage() {
        begin(1)
        recorder.screen("/home", t)
        for i in 0..<30 {
            frame(a, i * 100)
            recorder.close()
        }
        touch(1, 1, 3100)
        touch(300, 300, 3200)
        frame(a, 61_000)
        recorder.close()
        XCTAssertEqual(link.sent.last?.kinds, ["size", "page", "nav", "click", "click"])
    }

    func testWifiOnlyIsSaidToTheQueueAndNonsenseIsOff() {
        recorder.visit("device0001", session: "visit0001", startedAt: t, wanted: wanted(1, 0, [("wifi_only", .bool(true))]), draw: 0)
        XCTAssertEqual(link.state.withLock { $0.wifiOnly }, true)
        XCTAssertNil(Wanted(wanted(.nan, 7)))
        XCTAssertNil(Wanted(["enabled": "yes", "sample_rate": 1]))
        XCTAssertNil(Wanted(["enabled": .bool(true), "sample_rate": "1"]))
        XCTAssertTrue(ScreenPattern.all([" ", ""]).isEmpty)
    }

    func testTheStretchesOfAPattern() {
        let has = { (pattern: String, screen: String) in ScreenPattern.all([pattern])[0].matches(screen) }
        XCTAssertTrue(has("/a/*/b/*/c", "/a/1/b/2/3/c"))
        XCTAssertTrue(has("*", "/anything"))
        XCTAssertTrue(has("/a**b", "/a/b"))
        XCTAssertFalse(has("/a/*/b/*/c", "/a/1/2/c"))
        XCTAssertFalse(has("/aa*aa", "/aaa"))  // the two ends may not be the same letters
    }
}
