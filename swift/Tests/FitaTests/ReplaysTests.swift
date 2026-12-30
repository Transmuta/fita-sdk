import Foundation
import XCTest

@testable import Fita

/// What the SDK tells whoever takes the pictures of the session recording, and what it takes from them.
final class ReplaysTests: XCTestCase {
    /// Whoever takes the pictures: writes down what it is told, and has one more chunk when it is turned off.
    private final class Pictures: ReplayListener {
        let link: any ReplayLink
        private let notes = Locked<(told: [String], visits: [String])>(([], []))

        init(_ link: any ReplayLink) { self.link = link }

        var told: [String] { notes.withLock { $0.told } }
        var visits: [String] { notes.withLock { $0.visits } }
        private func note(_ what: String) { notes.withLock { $0.told.append(what) } }

        func visit(_ visitor: String?, session: String, startedAt: Int64, wanted: JSON) {
            notes.withLock { $0.visits.append("\(visitor ?? "nobody") \(session) \(startedAt)") }
            note(visitor == nil ? "nothing" : "visit \(wanted["sample_rate"]?.number ?? -1)")
        }
        func screen(_ path: String) { note("screen \(path)") }
        func error(_ message: String, where place: String, isLast: Bool) {
            note("error \(message) at \(place)\(isLast ? ", the last" : "")")
        }
        func backgrounded() { note("back") }
        func closed() {
            note("closed")
            link.send(.object([("seq", .int(9))]))
        }
    }

    private struct Refused: LocalizedError {
        var errorDescription: String? { "could not pay: password=hunter22" }
    }

    private struct App {
        let client: Client
        let net: FakeTransport
        let console: Console
        let folder: URL

        func send(_ seq: Int64, _ pictures: Pictures) { pictures.link.send(.object([("seq", .int(seq))])) }
        var chunks: [JSON] { net.to("/v1/replay").compactMap(\.json) }
        /// The chunks still on the device.
        var stored: Int {
            (try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("queue/replay").path))?.count ?? 0
        }
        func close() async { _ = await client.close(timeout: 0.1) }
    }

    private func app(
        _ folder: URL = temporaryFolder(), answer: SendResult? = nil, onWifi: Bool = true, clock: Clock? = nil,
        change: (inout FitaOptions) -> Void = { _ in }
    ) -> App {
        let net = FakeTransport()
        let console = Console()
        net.answer("/v1/app", answer ?? .ok(Data(#"{"traces":{"sample_rate":0},"replay":{"enabled":true,"sample_rate":1}}"#.utf8)))
        let client = makeClient(transport: net, console: console, clock: clock) { $0.onWifi = { onWifi } }
        client.start(key: publicKey, options: options(folder, change))
        return App(client: client, net: net, console: console, folder: folder)
    }

    private func listen(_ app: App) throws -> Pictures {
        var pictures: Pictures?
        XCTAssertTrue(
            app.client.onReplay { link in
                let new = Pictures(link)
                pictures = new
                return new
            })
        return try XCTUnwrap(pictures)
    }

    private func on(_ app: App, wifiOnly: Bool = false) throws -> Pictures {
        let pictures = try listen(app)
        XCTAssertTrue(eventually { pictures.told.contains("visit 1.0") })
        pictures.link.open(wifiOnly: wifiOnly)
        return pictures
    }

    // MARK: - Turning on

    func testOnlyOneTakesThePicturesAndNobodyInDevelopment() async throws {
        let app = app()
        _ = try on(app)
        XCTAssertFalse(app.client.onReplay { Pictures($0) })
        await app.close()
        let development = self.app { $0.env = "development" }
        XCTAssertFalse(development.client.onReplay { Pictures($0) })
        await development.close()
        XCTAssertFalse(makeClient().onReplay { Pictures($0) })
    }

    func testWithoutFitasAnswerThereIsNoVisit() async throws {
        let app = app(answer: .retry(after: nil))
        let pictures = try listen(app)
        XCTAssertTrue(eventually { !app.net.to("/v1/app").isEmpty })
        app.client.waitIdle()
        XCTAssertFalse(pictures.told.contains { $0.hasPrefix("visit") })
        await app.close()
    }

    /// The device traces ask the same thing, and one answer is good for both.
    func testOneQuestionIsForTheTracesToo() async throws {
        let app = app()
        _ = try on(app)
        app.client.waitIdle()
        XCTAssertEqual(app.net.to("/v1/app").count, 1)
        await app.close()
        let again = self.app(app.folder)
        _ = try on(again)
        XCTAssertEqual(again.net.to("/v1/app").count, 0, "the answer is good for five minutes, also in another launch")
        await again.close()
    }

    // MARK: - What it is told

    func testTheScreenAndTheErrorAreToldWithoutWhatIsSecret() async throws {
        let app = app()
        let pictures = try on(app)
        app.client.screen("Checkout")
        app.client.identify("u_1")
        _ = app.client.captureError(Refused(), nil)
        XCTAssertTrue(eventually { pictures.told.contains { $0.hasPrefix("error ") } })
        XCTAssertTrue(pictures.told.contains("screen \(Screen.template("Checkout"))"))
        app.client.failed("nor here: password=hunter22", where: "Cart.dart:4")
        XCTAssertEqual(pictures.told.last?.hasSuffix(" at Cart.dart:4"), true)
        app.client.recordUncaught(type: "NSRangeException", value: "password=hunter22", addresses: [])
        XCTAssertEqual(pictures.told.last?.hasSuffix(", the last"), true)
        XCTAssertFalse(pictures.told.joined().contains("hunter22"), "\(pictures.told)")
        XCTAssertEqual(pictures.link.personId, "u_1")
        XCTAssertEqual(pictures.link.env, "production")
        app.client.backgrounded()
        XCTAssertTrue(pictures.told.contains("back"))
        await app.close()
    }

    /// Half an hour away, and the visit is another.
    func testANewVisitIsTold() async throws {
        let clock = Clock()
        let app = app(clock: clock)
        let pictures = try on(app)
        clock.advance(31 * 60)
        app.client.screen("/cart")
        app.client.waitIdle()
        XCTAssertGreaterThan(Set(pictures.visits).count, 1, "\(pictures.visits)")
        await app.close()
    }

    /// React Native and Flutter bring the visit of their own SDK, and take it away when the user withdraws consent.
    func testTheVisitOfTheOuterSdkTakesThePlaceOfThisOne() async throws {
        let app = app { $0.hybrid = true }
        let pictures = try listen(app)
        app.client.visit("v_outer", session: "s_outer", startedAt: 1_700_000_000_000)
        XCTAssertTrue(eventually { pictures.visits.contains("v_outer s_outer 1700000000000") })
        pictures.link.save(.object([("session", .string("s_outer"))]))
        XCTAssertEqual(pictures.link.saved()?["session"]?.string, "s_outer")
        app.client.visit("v_outer", session: "s_other", startedAt: .nan)
        XCTAssertEqual(pictures.told.last, "nothing")
        pictures.link.open(wifiOnly: false)
        app.send(3, pictures)
        app.client.waitIdle()
        XCTAssertNil(pictures.link.saved())
        XCTAssertTrue(app.chunks.isEmpty)
        await app.close()
        let native = self.app()
        native.client.visit("v_outer", session: "s_outer", startedAt: 1)
        let own = try on(native)
        XCTAssertFalse(own.visits.contains { $0.hasPrefix("v_outer") })
        await native.close()
    }

    // MARK: - What it sends

    /// Turning the SDK off does not wait for the recording to be sent: what is left goes when the app opens again.
    func testTheLastChunkIsKeptWhenTheSdkIsTurnedOff() async throws {
        let app = app()
        let pictures = try on(app)
        app.net.answer("/v1/replay", .retry(after: nil))
        await app.close()
        XCTAssertEqual(pictures.told.last, "closed")
        app.send(10, pictures)  // too late
        let again = self.app(app.folder)
        _ = try on(again)
        XCTAssertTrue(eventually { !again.chunks.isEmpty })
        XCTAssertEqual(again.chunks.map(\.text), [#"{"seq":9}"#])
        await again.close()
    }

    func testAChunkGoesToItsOwnAddress() async throws {
        let app = app()
        let pictures = try on(app)
        app.send(1, pictures)
        pictures.link.settle()
        XCTAssertTrue(eventually { app.chunks.count == 1 })
        XCTAssertTrue(app.net.to("/v1/replay")[0].headers.values.contains { $0.contains(publicKey) })
        XCTAssertGreaterThan(pictures.link.meter.take(), 4, "what the system takes to send it is counted")
        await app.close()
    }

    func testWithWifiOnlyItWaitsOnTheDevice() async throws {
        let app = app(onWifi: false)
        let pictures = try on(app, wifiOnly: true)
        app.send(1, pictures)
        pictures.link.settle()
        XCTAssertEqual(app.stored, 1)
        XCTAssertTrue(app.chunks.isEmpty)
        await app.close()
    }

    func testWithoutConsentNothingStays() async throws {
        let app = app()
        let pictures = try on(app)
        app.net.answer("/v1/replay", .retry(after: nil))
        app.send(1, pictures)
        pictures.link.settle()
        XCTAssertEqual(app.stored, 1)
        app.client.consent(false)
        XCTAssertEqual(pictures.told.last, "nothing")
        app.send(2, pictures)
        app.client.waitIdle()
        XCTAssertEqual(app.stored, 0)
        await app.close()
    }

    /// `answers` in `contract/device_replay.json`.
    func testWhatFitaAnswersMayEndIt() async throws {
        let cases = [
            (403, "replay_off", true, 0), (403, "replay_page_off", false, 0), (413, "too_large", false, 0), (401, "bad_key", true, 1),
        ]
        for (status, code, ends, warnings) in cases {
            let app = app()
            let pictures = try on(app)
            app.net.answer("/v1/replay", .refused(status: status, code: code))
            app.send(1, pictures)
            XCTAssertTrue(eventually { app.chunks.count == 1 })
            if ends { XCTAssertTrue(eventually { pictures.told.contains("nothing") }, code) }
            app.client.waitIdle()
            XCTAssertEqual(pictures.told.contains("nothing"), ends, code)
            XCTAssertEqual(app.console.all.count, warnings, code)
            app.send(2, pictures)
            pictures.link.settle()
            XCTAssertEqual(app.stored, ends ? 0 : 1, code)
            await app.close()
        }
    }

    /// Fita refused the key: there is nobody to send to.
    func testARefusedKeyRecordsNothing() async throws {
        let app = app(answer: .refused(status: 401, code: "bad_key"))
        let pictures = try listen(app)
        XCTAssertTrue(eventually { pictures.told.contains("nothing") })
        await app.close()
    }

    // MARK: - gzip

    func testTheFrameOfGzip() throws {
        XCTAssertEqual(Gzip.sum(Data("123456789".utf8)), 0xCBF4_3926)  // the check value of CRC-32
        // a stored block, which is raw deflate with nothing compressed
        let text = Data("fita".utf8)
        let block = Data([1, 4, 0, 0xFB, 0xFF]) + text
        let file = temporaryFolder().appendingPathComponent("a.gz")
        try Gzip.frame(block, of: text).write(to: file)
        #if os(Linux)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["gzip", "-t", file.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        #endif
        #if canImport(Compression)
        let long = Data(String(repeating: "one more event ", count: 1000).utf8)
        XCTAssertLessThan(try XCTUnwrap(Gzip.pack(long)).count, long.count / 5)
        #else
        XCTAssertNil(Gzip.pack(text))
        #endif
    }
}
