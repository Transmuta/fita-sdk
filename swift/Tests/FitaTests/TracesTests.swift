import Foundation
import XCTest

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@testable import Fita

/// The device traces, from what happens in the app to the request Fita receives (`contract/device_spans.json`), with a
/// fake network and clock. What only iOS says (the controllers, the tasks of `URLSession`) comes in here by the same
/// calls the hooks make.
final class TracesTests: XCTestCase {
    private static let on = SendResult.ok(Data(#"{"traces":{"sample_rate":1}}"#.utf8))
    private static let off = SendResult.ok(Data(#"{"traces":{"sample_rate":0}}"#.utf8))
    /// The moment of the contract.
    private static let t0 = 1_798_459_200_000.0
    private let api = "https://api.shop.example"

    /// An app with the SDK on, its network and its clock.
    private final class Phone {
        let transport = FakeTransport()
        let console = Console()
        let clock = Clock(Date(timeIntervalSince1970: TracesTests.t0 / 1000))
        let folder: URL
        var client: Client

        init(
            _ settings: SendResult = TracesTests.on, folder: URL = temporaryFolder(), waits: Bool = true, device: Device? = nil,
            change: (inout FitaOptions) -> Void = { _ in }
        ) {
            self.folder = folder
            transport.answer("/v1/app", settings)
            client = makeClient(transport: transport, console: console, clock: clock) { deps in
                if let device { deps.device = device }
            }
            client.start(key: publicKey, options: options(folder, change))
            if waits { answered() }
        }

        /// Waits for Fita to say how much to send.
        func answered() {
            XCTAssertTrue(eventually { FileManager.default.fileExists(atPath: self.folder.appendingPathComponent("app.json").path) })
            client.waitIdle()
        }

        /// A request of the app's. The header it left with.
        @discardableResult
        func call(
            _ url: String, _ method: String = "GET", status: Int = 200, failure: RequestFailure? = nil, ms: Double = 10,
            given: String? = nil
        ) -> String? {
            let (header, call) = client.request(method, URL(string: url)!, given: given)
            call?.began()
            clock.advance(ms / 1000)
            call?.ended(status: status, failure: failure)
            return header
        }

        var asked: Int { transport.to("/v1/app").count }
        var bodies: [JSON] { transport.to("/v1/traces").compactMap(\.json) }
        var spans: [JSON] { bodies.flatMap { $0["resourceSpans"]?.array?.first?["scopeSpans"]?.array?.first?["spans"]?.array ?? [] } }
        var names: [String] { spans.compactMap { $0["name"]?.string } }
        /// The files of the traces' queue on the device.
        var stored: [String] {
            let queue = folder.appendingPathComponent("queue/spans")
            let files = (try? FileManager.default.contentsOfDirectory(atPath: queue.path)) ?? []
            return files.compactMap { FileManager.default.contents(atPath: queue.appendingPathComponent($0).path) }
                .map { String(decoding: $0, as: UTF8.self) }
        }

        @discardableResult
        func flush(_ timeout: TimeInterval = 60) async -> Bool { await client.flush(timeout: timeout) }
        func close() async { _ = await client.close(timeout: 0.1) }
    }

    private func attribute(_ span: JSON?, _ name: String) -> String? {
        let value = span?["attributes"]?.array?.first { $0["key"]?.string == name }?["value"]
        return value?["stringValue"]?.string ?? value?["intValue"]?.string
    }

    private func milliseconds(_ span: JSON) -> Double {
        let time = { (key: String) in UInt64(span[key]?.string ?? "") ?? 0 }
        return Double(time("endTimeUnixNano") - time("startTimeUnixNano")) / 1e6
    }

    // MARK: - The contract

    private func happened(_ what: JSON) throws -> DeviceSpan.Happened {
        let kind = try XCTUnwrap(what["kind"]?.string)
        if kind == "app.start" { return .start(try XCTUnwrap(AppStart.Kind(rawValue: what["start"]?.string ?? ""))) }
        if kind == "screen" { return .screen(what["screen"]?.string ?? "") }
        XCTAssertEqual(kind, "request")
        return .request(
            method: what["method"]?.string ?? "", url: what["url"]?.string ?? "", screen: what["screen"]?.string,
            status: Int(what["status"]?.number ?? 0), failure: what["failure"]?.string.flatMap(RequestFailure.init(rawValue:)))
    }

    func testFromWhatHappenedToTheSpan() throws {
        let file = try contract("device_spans.json")
        XCTAssertEqual(file["span_id_prefix"]?.string, Ids.deviceMark)
        XCTAssertEqual(Set(file["failures"]?.array?.compactMap(\.string) ?? []), Set(RequestFailure.allCases.map(\.rawValue)))
        let cases = file["cases"]?.array ?? []
        XCTAssertGreaterThan(cases.count, 10)
        let ids = SpanIds(trace: "0af7651916cd43dd8448eb211c80319c", span: "f17af17a00000001")
        for item in cases {
            let what = try XCTUnwrap(item["happened"])
            let span = try XCTUnwrap(
                DeviceSpan(try happened(what), start: Self.t0, ms: what["ms"]?.number ?? -1, session: "visit0001"))
            let clean = Redact().cleanItem(type: "span", span.data)
            XCTAssertEqual(span.otlp(clean, ids), item["span"], item["name"]?.string ?? "")
        }
    }

    /// The same cases, through the whole app, to the request.
    func testFromTheAppToTheRequest() async throws {
        let file = try contract("device_spans.json")
        for item in file["cases"]?.array ?? [] {
            let name = item["name"]?.string ?? ""
            let what = try XCTUnwrap(item["happened"])
            let ms = what["ms"]?.number ?? 0
            let folder = temporaryFolder()
            // the visit of the contract, which was going on
            JSONFile.write(
                .object([
                    ("visitor", .string("visitor0001")), ("session", .string("visit0001")), ("started", .double(Self.t0 / 1000)),
                    ("last", .double(Self.t0 / 1000)),
                ]), to: folder.appendingPathComponent("visit.json"))
            let phone = Phone(folder: folder) { $0.tracePropagationTargets = ["api.shop.example"] }
            switch try happened(what) {
            case .start(let kind):
                phone.clock.advance(ms / 1000)
                phone.client.measured(.start(.init(kind: kind, from: Self.t0, ms: ms)))
            case .screen(let screen):
                phone.clock.advance(ms / 1000)
                phone.client.measured(.screen(.init(name: screen, from: Self.t0, ms: ms)))
            case .request(let method, let url, let screen, let status, let failure):
                phone.client.screen(screen ?? "")
                phone.call(url, method.lowercased(), status: status, failure: failure, ms: ms)
            }
            await phone.flush()
            XCTAssertEqual(phone.spans.count, 1, name)
            let sent = try XCTUnwrap(phone.spans.first)
            let trace = try XCTUnwrap(sent["traceId"]?.string)
            let span = try XCTUnwrap(sent["spanId"]?.string)
            XCTAssertNotNil(trace.range(of: "^[0-9a-f]{32}$", options: .regularExpression), trace)
            XCTAssertNotNil(span.range(of: "^\(Ids.deviceMark)[0-9a-f]{8}$", options: .regularExpression), span)
            let expected = try XCTUnwrap(item["span"])
            // the fake clock is a floating number: the time in microseconds may be one away
            for key in ["startTimeUnixNano", "endTimeUnixNano"] {
                let got = Int64(sent[key]?.string ?? "") ?? 0
                let want = Int64(expected[key]?.string ?? "") ?? 1
                XCTAssertLessThanOrEqual(abs(got - want), 1000, "\(name): \(key)")
            }
            let same = ["traceId", "spanId", "startTimeUnixNano", "endTimeUnixNano"].reduce(sent) { $0.setting($1, expected[$1] ?? .null) }
            XCTAssertEqual(same, expected, name)
            await phone.close()
        }
    }

    func testAddresses() throws {
        let file = try contract("device_spans.json")
        for item in file["urls"]?.array ?? [] {
            let input = item["input"]?.string ?? ""
            XCTAssertEqual(Address(input)?.url ?? "", item["expected"]?.string, input)
        }
        let breadcrumbs = try contract("breadcrumbs.json")
        XCTAssertEqual(Address.secretHosts, breadcrumbs["secret_hosts"]?.array?.compactMap(\.string))
        XCTAssertEqual(breadcrumbs["secret_segments"]?["min_mixed"], .int(Int64(Address.minMixed)))
        XCTAssertEqual(breadcrumbs["secret_segments"]?["min_any"], .int(Int64(Address.minAny)))

        XCTAssertEqual(Address(#"HTTPS://API.shop.example:443/a b\c"#)?.url, "\(api)/a%20b/c")
        XCTAssertEqual(Address("http://[::1]:8080/x")?.url, "http://[::1]:8080/x")
        XCTAssertEqual(Address("http://discord.com")?.url, "http://discord.com/")
        XCTAssertEqual(Address("\(api)/" + String(repeating: "word/", count: 400))?.path.count, 1000)
        // one that hides its host, or has none
        let unreadable = [
            #"http://a\@b.example/x"#, "https://ana:se/cret@b.example/x", "/relative", "https:///x", "https://a:123456/", "http://[::1/x",
            "http://[zz]/x", "http://a b/x", "https://a:b/",
        ]
        for address in unreadable { XCTAssertNil(Address(address), address) }
    }

    func testScreens() throws {
        for item in try contract("device_spans.json")["screens"]?.array ?? [] {
            let input = item["input"]?.string ?? ""
            XCTAssertEqual(Screen.template(input), item["expected"]?.string, input)
        }
        XCTAssertEqual(Screen.template(nil), "")
        XCTAssertEqual(Screen.template(String(repeating: "word/", count: 100)).count, 300)
    }

    func testWhichSpansGo() async throws {
        for item in try contract("traces.json")["cases"]?.array ?? [] {
            let trace = try XCTUnwrap(item["trace_id"]?.string)
            let rate = try XCTUnwrap(item["rate"]?.number)
            XCTAssertEqual(Ids.sampled(trace, rate: rate), try XCTUnwrap(item["expected"]?.bool), "\(trace) at \(rate)")
        }
        let cases = try contract("device_spans.json")["sending"]?["cases"]?.array ?? []
        XCTAssertFalse(cases.isEmpty)
        for item in cases {
            let rate = try XCTUnwrap(item["rate"]?.number)
            let trace = try XCTUnwrap(item["trace_id"]?.string)
            let failed = item["error"]?.bool ?? false
            XCTAssertEqual(rate > 0 && (failed || Ids.sampled(trace, rate: rate)), item["sent"]?.bool, "\(trace) at \(rate)")
        }
        XCTAssertFalse(Ids.sampled("not hexadecimal", rate: 0.5))

        // so low a rate that only what goes at any rate does: an aborted one is not a failure
        let phone = Phone(.ok(Data(#"{"traces":{"sample_rate":0.0000000001}}"#.utf8)))
        phone.call("\(api)/ok")
        phone.call("\(api)/failed", status: 503)
        phone.call("\(api)/offline", failure: .offline)
        phone.call("\(api)/aborted", failure: .abort)
        await phone.flush()
        XCTAssertEqual(phone.names, ["GET /failed", "GET /offline"])
        await phone.close()
    }

    func testHowMuchToSend() async throws {
        let settings = try XCTUnwrap(contract("device_spans.json")["settings"])
        for item in settings["cases"]?.array ?? [] {
            let name = item["name"]?.string ?? ""
            let answer = item["answer"].flatMap { $0 == .null ? nil : $0 }
            let rate = item["rate"]?.number ?? 0
            let traces = item["code"]?["traces"]?.bool ?? true
            let consent = item["consent"]?.bool ?? true
            let isAsked = traces && consent
            let phone = Phone(answer.map { .ok(Data($0.text.utf8)) } ?? .retry(after: nil), waits: isAsked && answer != nil) { o in
                o.traces = traces
                o.consent = consent ? .granted : .pending
            }
            if isAsked, let answer { XCTAssertEqual(AppSettings.rate(answer["traces"]?["sample_rate"]), rate, name) }
            // a failed one goes at any rate above zero
            phone.call("\(api)/a", status: 503)
            await phone.flush()
            XCTAssertEqual(phone.spans.count, rate > 0 ? 1 : 0, name)
            let asked = phone.transport.to("/v1/app").first
            XCTAssertEqual(asked != nil, isAsked, name)
            if let asked {
                XCTAssertEqual(asked.method, "GET")
                XCTAssertTrue(asked.url.hasSuffix("/v1/app?key=\(publicKey)"), asked.url)
                XCTAssertEqual(asked.body, "")
            }
            await phone.close()
        }
    }

    func testTheEnvelope() async throws {
        let envelope = try XCTUnwrap(contract("device_spans.json")["envelope"])
        let resource = try XCTUnwrap(envelope["resource"])
        let phone = Phone(
            device: Device(osName: "Android", osVersion: "1", model: "x", appVersion: nil, appBuild: nil, appIdentifier: nil)
        ) { o in
            o.service = resource["service.name"]?.string
            o.release = resource["service.version"]?.string
        }
        phone.call("\(api)/a")
        await phone.flush()
        let sent = try XCTUnwrap(phone.transport.to(envelope["path"]?.string ?? "").first)
        XCTAssertEqual(sent.method, envelope["method"]?.string)
        XCTAssertEqual(sent.headers["Content-Type"], envelope["content_type"]?.string)
        XCTAssertEqual(sent.headers["Authorization"], "Bearer \(publicKey)")
        let attributes = phone.bodies.first?["resourceSpans"]?.array?.first?["resource"]?["attributes"]?.array ?? []
        XCTAssertEqual(JSON.object(attributes.map { ($0["key"]?.string ?? "", $0["value"]?["stringValue"] ?? .null) }), resource)
        await phone.close()

        let names = envelope["os_names"]?.array?.compactMap(\.string) ?? []
        for (model, name) in [("iPhone16,2", "iOS"), ("iPad14,1", "iPadOS")] {
            let device = Device(osName: "iOS", osVersion: "19", model: model, appVersion: nil, appBuild: nil, appIdentifier: nil)
            XCTAssertEqual(device.tracesName, name)
            XCTAssertTrue(names.contains(name))
        }
    }

    func testARequestHasAtMostWhatFitaTakes() async throws {
        let limits = try XCTUnwrap(contract("device_spans.json")["envelope"]?["limits"])
        let phone = Phone { $0.service = String(repeating: "s", count: 5000) }
        for i in 0..<250 { phone.call("\(api)/" + String(repeating: "word/", count: 60) + "\(i)") }
        await phone.flush()
        XCTAssertEqual(Set(phone.names).count, 250)
        XCTAssertGreaterThan(phone.bodies.count, 2)
        for sent in phone.transport.to("/v1/traces") {
            XCTAssertLessThanOrEqual(Double(sent.body.utf8.count), limits["body_bytes"]?.number ?? 0)
        }
        for body in phone.bodies {
            let spans = body["resourceSpans"]?.array?.first?["scopeSpans"]?.array?.first?["spans"]?.array ?? []
            XCTAssertLessThanOrEqual(Double(spans.count), limits["spans"]?.number ?? 0)
        }
        await phone.close()
    }

    // MARK: - How much to send, over time

    func testWhatHappensBeforeTheAnswerWaitsForIt() async {
        let phone = Phone(.retry(after: nil), waits: false)
        for i in 0..<40 { phone.call("\(api)/\(i)") }
        await phone.flush()
        XCTAssertEqual(phone.bodies, [])
        // asked again by itself
        phone.transport.answer("/v1/app", Self.on)
        phone.answered()
        await phone.flush()
        XCTAssertEqual(phone.names, (0..<30).map { "GET /\($0)" })
        await phone.close()
    }

    func testAnOutageIsNotAFlood() {
        var waits: [TimeInterval] = []
        for _ in 0..<9 { waits.append(AppSettings.next(waits.last ?? 0)) }
        XCTAssertEqual(waits, [1, 2, 4, 8, 16, 32, 60, 60, 60])
    }

    func testTheAnswerIsGoodForFiveMinutes() async {
        let phone = Phone()
        await phone.close()
        phone.client = makeClient(transport: phone.transport, clock: phone.clock)
        phone.client.start(key: publicKey, options: options(phone.folder))
        phone.client.waitIdle()
        phone.call("\(api)/a")
        await phone.flush()
        XCTAssertEqual(phone.asked, 1, "the next launch uses the one that was stored")
        XCTAssertEqual(phone.names, ["GET /a"])

        phone.transport.answer("/v1/app", Self.off)
        phone.clock.advance(5 * 60)
        // the last answer applies while the new one doesn't come, and a span asks for it
        phone.call("\(api)/b")
        await phone.flush()
        XCTAssertTrue(eventually { phone.asked == 2 })
        XCTAssertTrue(eventually { !phone.client.measuresTraces })
        phone.call("\(api)/c")
        await phone.flush()
        XCTAssertEqual(phone.names, ["GET /a", "GET /b"])

        // turned on again: whoever comes back to the app asks
        phone.transport.answer("/v1/app", Self.on)
        phone.client.foregrounded()
        phone.client.waitIdle()
        XCTAssertEqual(phone.asked, 2, "the last answer is still good")
        phone.clock.advance(5 * 60)
        phone.client.backgrounded()
        phone.client.foregrounded()
        XCTAssertTrue(eventually { phone.client.measuresTraces })
        phone.call("\(api)/d")
        await phone.flush()
        XCTAssertEqual(phone.names, ["GET /a", "GET /b", "GET /d"])
        await phone.close()
    }

    func testAStoredAnswerThatDoesNotCount() async {
        let stored: [(key: String, host: String, at: Double)] = [
            ("fita_br_pub_other1234567890", "http://127.0.0.1:9", 0), (publicKey, "https://collector.example", 0),
            (publicKey, "http://127.0.0.1:9", -300), (publicKey, "http://127.0.0.1:9", 60),
        ]
        for (key, host, at) in stored {
            let folder = temporaryFolder()
            JSONFile.write(
                .object([
                    ("key", .string(key)), ("host", .string(host)), ("at", .double(Self.t0 / 1000 + at)),
                    ("traces", .object([("sample_rate", .int(1))])),
                ]), to: folder.appendingPathComponent("app.json"))
            let phone = Phone(.retry(after: nil), folder: folder, waits: false)
            XCTAssertTrue(eventually { phone.asked == 1 }, "\(key) \(host) \(at)")
            await phone.close()
        }
    }

    func testARefusedQuestionTurnsThemOff() async {
        for refusal in [(401, "invalid_key"), (404, "http_404"), (302, "redirect")] {
            let phone = Phone(.refused(status: refusal.0, code: refusal.1), waits: false)
            phone.call("\(api)/a")
            XCTAssertTrue(eventually { !phone.client.measuresTraces })
            phone.clock.advance(10 * 60)
            phone.client.foregrounded()
            phone.call("\(api)/b")
            await phone.flush()
            XCTAssertEqual(phone.asked, 1)
            XCTAssertEqual(phone.bodies, [])
            XCTAssertEqual(phone.console.all, [])
            await phone.close()
        }
    }

    func testARefusedSpan() async {
        // off in the project: nothing more in this run, and nothing to warn about
        let phone = Phone()
        phone.transport.answer("/v1/traces", .refused(status: 403, code: "public_key"))
        phone.call("\(api)/a")
        await phone.flush()
        XCTAssertTrue(eventually { !phone.client.measuresTraces })
        phone.call("\(api)/b")
        phone.client.log(.info, "the rest carries on", nil)
        phone.clock.advance(10 * 60)
        phone.client.foregrounded()
        await phone.flush()
        XCTAssertEqual(phone.bodies.count, 1)
        XCTAssertEqual(phone.asked, 1)
        XCTAssertEqual(phone.transport.to("/v1/logs").count, 1)
        XCTAssertEqual(phone.stored, [])
        XCTAssertEqual(phone.console.all, [])
        await phone.close()

        let other = Phone()
        other.transport.answer("/v1/traces", .refused(status: 413, code: "too_large"))
        other.call("\(api)/a")
        await other.flush()
        XCTAssertEqual(other.console.all, ["[fita] traces: rejected (413 too_large)."])
        XCTAssertTrue(other.client.measuresTraces)
        await other.close()
    }

    // MARK: - Consent

    func testPendingConsentAsksAndMeasuresNothing() async {
        let phone = Phone(waits: false) { $0.consent = .pending }
        let (_, before) = phone.client.request("GET", URL(string: "\(api)/before")!)
        XCTAssertNil(before)
        phone.client.measured(.start(.init(kind: .cold, from: Self.t0, ms: 812)))
        phone.client.waitIdle()
        XCTAssertEqual(phone.asked, 0)
        XCTAssertFalse(phone.client.watchesRequests)
        phone.client.consent(true)
        phone.answered()
        phone.call("\(api)/after")
        await phone.flush()
        XCTAssertEqual(phone.names, ["GET /after"], "what happened before the yes is never sent")
        await phone.close()
    }

    func testWithdrawnConsentDeletesWhatWaited() async {
        let phone = Phone()
        phone.transport.answer("/v1/traces", .retry(after: nil))
        phone.call("\(api)/a")
        let (_, going) = phone.client.request("GET", URL(string: "\(api)/going")!)
        going?.began()
        phone.client.backgrounded()
        phone.client.waitIdle()
        XCTAssertEqual(phone.stored.count, 1)
        phone.client.foregrounded()
        phone.client.consent(false)
        going?.ended(status: 200)
        phone.call("\(api)/b")
        phone.client.waitIdle()
        XCTAssertEqual(phone.stored, [])
        phone.transport.answer("/v1/traces", .ok(Data()))
        phone.transport.reset()
        await phone.flush()
        XCTAssertEqual(phone.bodies, [])

        phone.client.consent(true)
        phone.call("\(api)/c")
        await phone.flush()
        XCTAssertEqual(phone.names, ["GET /c"])
        await phone.close()
    }

    func testWithdrawnBeforeTheAnswerStopsAsking() async throws {
        let phone = Phone(.retry(after: nil), waits: false)
        phone.call("\(api)/held")
        XCTAssertTrue(eventually { phone.asked == 1 })
        phone.client.consent(false)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(phone.asked, 1)
        phone.transport.answer("/v1/app", Self.on)
        phone.client.consent(true)
        phone.answered()
        await phone.flush()
        XCTAssertEqual(phone.bodies, [])
        await phone.close()
    }

    // MARK: - Offline

    func testWhatNeverLeftWaitsForTheNextLaunch() async {
        let first = Phone()
        first.transport.answer("/v1/traces", .retry(after: nil))
        first.call("\(api)/cart", failure: .offline)
        await first.close()
        first.client.waitIdle()
        XCTAssertEqual(first.stored.count, 1)

        // past the 5 minutes, not even the stored ones go before Fita's answer
        first.clock.advance(6 * 60)
        let folder = first.folder
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("app.json"))
        let second = Phone(.retry(after: nil), folder: folder, waits: false)
        second.client.log(.info, "x", nil)
        let emptied = await second.flush()
        XCTAssertTrue(emptied, "and nobody waits for them")
        XCTAssertEqual(second.bodies, [])
        XCTAssertEqual(second.stored.count, 1)
        second.transport.answer("/v1/app", .ok(Data(#"{"traces":{"sample_rate":0.1}}"#.utf8)))
        second.answered()
        await second.flush()
        XCTAssertEqual(second.names, ["GET /cart"])
        XCTAssertEqual(attribute(second.spans.first, "error.type"), "offline")
        XCTAssertEqual(second.stored, [])
        await second.close()
    }

    func testTurnedOffInTheMeantimeTheStoredOnesAreThrownAway() async throws {
        let folder = temporaryFolder()
        let queue = folder.appendingPathComponent("queue/spans")
        try FileManager.default.createDirectory(at: queue, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: queue.appendingPathComponent("\(Int(Self.t0))-1-1.fita"))
        let phone = Phone(Self.off, folder: folder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: queue.path))
        await phone.flush()
        XCTAssertEqual(phone.bodies, [])
        await phone.close()
    }

    func testAFullQueueDropsTheOnesThatWentWellAndNeverAnError() async {
        let phone = Phone()
        for path in ["/v1/traces", "/api/1/envelope"] { phone.transport.answer(path, .retry(after: 60)) }
        _ = phone.client.captureError(NSError(domain: "the one that matters", code: 1), nil)
        phone.call("\(api)/failed", status: 503)
        phone.client.backgrounded()
        for i in 0..<900 { phone.call("\(api)/" + String(repeating: "word/", count: 80) + "\(i)") }
        phone.client.backgrounded()
        phone.client.waitIdle()
        let stored = phone.stored
        XCTAssertTrue(stored.contains { $0.contains("/failed") })
        XCTAssertFalse(stored.contains { $0.contains("word/0\"") }, "the oldest went first")
        XCTAssertLessThanOrEqual(stored.reduce(0) { $0 + $1.utf8.count }, Tracing.maxBuffer)
        let errors = phone.folder.appendingPathComponent("queue/errors").path
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: errors))?.count, 1)
        XCTAssertTrue(phone.console.all.contains { $0.contains("traces: the queue on the device is full") }, "\(phone.console.all)")
        await phone.close()
    }

    // MARK: - The traceparent and the span

    func testTheHeaderCarriesTheIdsOfTheSpan() async {
        let phone = Phone { $0.tracePropagationTargets = ["api.shop.example"] }
        let header = phone.call("\(api)/order")
        XCTAssertNil(phone.call("https://third.example/pay"), "an address outside the targets")
        XCTAssertNil(
            phone.call("\(api)/mine", given: "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01"), "the app's own header stays")
        await phone.flush()
        XCTAssertEqual(phone.names, ["GET /order", "GET /pay", "GET /mine"])
        let order = phone.spans.first
        XCTAssertEqual(header, "00-\(order?["traceId"]?.string ?? "")-\(order?["spanId"]?.string ?? "")-01")
        XCTAssertEqual(Set(phone.spans.map { $0["traceId"]?.string }).count, 3)
        await phone.close()
    }

    /// What the app puts in the request by itself, where the SDK cannot: an `async` one, an upload, a download.
    func testTheHeaderMadeForTheAppLinksOneRequest() async throws {
        let phone = Phone { $0.tracePropagationTargets = ["api.shop.example"] }
        let url = try XCTUnwrap(URL(string: "\(api)/photo"))
        let headers = (0..<102).compactMap { _ in phone.client.traceparent(for: url) }
        XCTAssertEqual(Set(headers).count, 102)
        func ids(_ span: JSON?) -> String { "00-\(span?["traceId"]?.string ?? "")-\(span?["spanId"]?.string ?? "")-01" }
        XCTAssertNil(phone.call("\(api)/first", given: headers[101]))
        phone.call("\(api)/again", given: headers[101])
        phone.call("\(api)/forgotten", given: headers[0])
        phone.call("\(api)/kept", given: headers[2])
        await phone.flush()
        XCTAssertEqual(phone.names, ["GET /first", "GET /again", "GET /forgotten", "GET /kept"])
        let sent = phone.spans.map(ids)
        XCTAssertEqual(sent.first, headers[101])
        XCTAssertEqual(sent.last, headers[2])
        XCTAssertEqual(Set(sent).count, 4, "two spans never have the same ids")
        XCTAssertFalse(sent.contains(headers[0]), "only the last 100 wait")
        await phone.close()
        XCTAssertNil(phone.client.request("GET", url).call, "off, nothing is measured")
    }

    /// The states `URLSessionTask` goes through, and what each path leaves.
    func testTheEndOfATaskHasToBeSure() async {
        let phone = Phone()
        func task(_ name: String, _ steps: [(TaskState, Int?, Error?)]) {
            let call = phone.client.request("GET", URL(string: "\(api)/\(name)")!).call
            for (state, status, error) in steps { call?.changed(to: state, status: status, error: error) }
        }
        task("answered", [(.running, nil, nil), (.completed, 200, nil)])
        task("dropped", [(.running, nil, nil), (.completed, 200, URLError(.networkConnectionLost))])
        task("cancelled", [(.running, nil, nil), (.canceling, nil, nil), (.completed, nil, URLError(.cancelled))])
        task("paused", [(.running, nil, nil), (.suspended, nil, nil), (.running, nil, nil), (.completed, 200, nil)])
        task("neither", [(.running, nil, nil), (.completed, nil, nil)])
        task("never", [(.canceling, nil, nil), (.completed, nil, URLError(.cancelled))])
        await phone.flush()
        // the failed ones go in a batch of their own, so the order is not the one they happened in
        let ends = phone.spans.map { span in
            "\(span["name"]?.string ?? "") \(attribute(span, "http.response.status_code") ?? "-") \(attribute(span, "error.type") ?? "-")"
        }
        XCTAssertEqual(ends.sorted(), ["GET /answered 200 -", "GET /cancelled - abort", "GET /dropped - network"])
        await phone.close()
    }

    func testWhichTasksBeginInResume() {
        XCTAssertTrue(TaskSight.begins(isTransfer: true, state: .suspended, bytesMoved: 0))
        XCTAssertFalse(TaskSight.begins(isTransfer: false, state: .suspended, bytesMoved: 0), "a socket")
        XCTAssertFalse(TaskSight.begins(isTransfer: true, state: .suspended, bytesMoved: 1), "it began before the hook")
        for state in [TaskState.running, .canceling, .completed, nil] {
            XCTAssertFalse(TaskSight.begins(isTransfer: true, state: state, bytesMoved: 0))
        }
        // the concrete class inherits, the two in the middle have their own, and `NSObject` has none
        XCTAssertEqual(TaskSight.owners([2, 2, 1, 1, nil]), [1, 3])
        XCTAssertEqual(TaskSight.owners([1]), [0])
        XCTAssertEqual(TaskSight.owners([Int?.none]), [])
    }

    func testOffTheHeaderStillGoesOnlyToTheTargets() async {
        for traces in [true, false] {
            let phone = Phone(Self.off, waits: traces) { o in
                o.tracePropagationTargets = ["api.shop.example"]
                o.traces = traces
            }
            let (header, call) = phone.client.request("GET", URL(string: "\(api)/order")!)
            XCTAssertNil(call)
            XCTAssertEqual(header?.dropFirst(36).prefix(8), Substring(Ids.deviceMark))
            XCTAssertNil(phone.call("https://third.example/pay"))
            XCTAssertTrue(phone.client.watchesRequests)
            await phone.flush()
            XCTAssertEqual(phone.bodies, [])
            XCTAssertEqual(phone.asked, traces ? 1 : 0)
            await phone.close()
            XCTAssertFalse(phone.client.watchesRequests)
        }
    }

    func testWhereTheyNeverAre() async {
        let development = Phone(waits: false) { $0.env = "development" }
        development.call("\(api)/order")
        XCTAssertFalse(development.client.watchesRequests)
        // the outer SDK has its own
        let folder = temporaryFolder()
        let transport = FakeTransport()
        let bridge = makeClient(transport: transport)
        bridge.start(key: publicKey, options: FitaBridge.onlyCrashes(options(folder)))
        XCTAssertNil(bridge.request("GET", URL(string: api)!).call)
        // and before the SDK is on
        XCTAssertNil(makeClient().request("GET", URL(string: api)!).call)
        await development.flush()
        _ = await bridge.flush(timeout: 60)
        XCTAssertEqual(development.asked + transport.to("/v1/app").count, 0)
        XCTAssertEqual(development.bodies, [])
        await development.close()
        _ = await bridge.close(timeout: 0.1)
    }

    func testFitasOwnRequestsAreNotTheApps() async {
        let phone = Phone { $0.tracePropagationTargets = ["127.0.0.1"] }
        XCTAssertNil(phone.call("http://127.0.0.1:9/v1/logs", "POST"))
        await phone.flush()
        XCTAssertEqual(phone.bodies, [])
        await phone.close()
    }

    func testOnlyTheFirstEndCounts() async {
        let phone = Phone()
        let (_, call) = phone.client.request("GET", URL(string: "\(api)/a")!)
        phone.clock.advance(5)
        call?.began()
        phone.clock.advance(0.1)
        call?.began()
        call?.ended(status: 0, failure: .abort)
        call?.ended(status: 200)
        // created and never sent
        phone.client.request("GET", URL(string: "\(api)/never")!).call?.ended(status: 0, failure: .abort)
        await phone.flush()
        XCTAssertEqual(phone.names, ["GET /a"])
        XCTAssertEqual(attribute(phone.spans.first, "error.type"), "abort")
        XCTAssertEqual(
            phone.spans.first.map(milliseconds) ?? 0, 100, accuracy: 0.01, "from when it went out, and not from when it was created")
        await phone.close()
    }

    /// iOS suspends an app that is not on the screen: the time would count while it was stopped.
    func testARequestThatCrossesTheBackgroundHasNoTime() async {
        let phone = Phone()
        func going(_ path: String) -> Tracing.Call? {
            let call = phone.client.request("GET", URL(string: "\(api)/\(path)")!).call
            call?.began()
            return call
        }
        // told again that it is on the screen, as at the launch and back from the control center
        let stayed = going("stayed")
        phone.client.foregrounded()
        stayed?.ended(status: 200)
        let left = going("left")
        phone.client.backgrounded()
        left?.ended(status: 200)
        let inside = going("inside")
        inside?.ended(status: 200)
        let returned = going("returned")
        phone.client.foregrounded()
        returned?.ended(status: 0, failure: .network)
        await phone.flush()
        XCTAssertEqual(Set(phone.names), ["GET /stayed", "GET /inside"])
        await phone.close()
    }

    func testAClockThatChangesDoesNotChangeHowLongItTook() async {
        let ticks = Clock()
        let clock = Clock()
        let transport = FakeTransport()
        transport.answer("/v1/app", Self.on)
        let client = makeClient(transport: transport) { deps in
            deps.now = clock.now
            deps.ticks = { ticks.now().timeIntervalSince1970 * 1000 }
        }
        client.start(key: publicKey, options: options(temporaryFolder()))
        let (_, call) = client.request("GET", URL(string: "\(api)/a")!)
        call?.began()
        ticks.advance(0.3)
        clock.advance(-3600)
        call?.ended(status: 200)
        XCTAssertTrue(
            eventually {
                client.waitIdle()
                return client.measuresTraces && !transport.to("/v1/app").isEmpty
            })
        clock.advance(3600)
        for _ in 0..<100 where transport.to("/v1/traces").isEmpty { _ = await client.flush(timeout: 0.1) }
        let body = transport.to("/v1/traces").first?.json
        let span = body?["resourceSpans"]?.array?.first?["scopeSpans"]?.array?.first?["spans"]?.array?.first
        XCTAssertEqual(span.map(milliseconds) ?? 0, 300, accuracy: 0.01)
        _ = await client.close(timeout: 0.1)

        XCTAssertNil(DeviceSpan(.start(.cold), start: .nan, ms: 1, session: ""))
        XCTAssertNil(DeviceSpan(.start(.cold), start: 1, ms: .infinity, session: ""))
        XCTAssertNil(DeviceSpan(.screen("?x"), start: 1, ms: 1, session: ""))
    }

    // MARK: - What leaves the device

    func testNothingPersonal() async {
        let phone = Phone()
        phone.client.screen("/user/ana@example.com/8123")
        phone.call("\(api)/users/529.982.247-25/orders?token=must-not-leak#must-not-leak", "post")
        phone.call("mailto:ana@example.com")
        await phone.flush()
        XCTAssertEqual(phone.names, ["POST /users/[redacted]/orders"])
        XCTAssertEqual(attribute(phone.spans.first, "fita.page"), "/user/:id/:id")
        let text = phone.bodies.map(\.text).joined()
        for secret in ["must-not-leak", "ana@", "529.982", "8123"] { XCTAssertFalse(text.contains(secret), secret) }
        await phone.close()
    }

    func testBeforeSendMayDropAndChangeASpan() async {
        let phone = Phone { o in
            o.beforeSend = { item in
                guard item.kind == .span else { return item }
                if item.data["name"] as? String == "GET /drop" { return nil }
                var item = item
                item.data = [
                    "traceId": "x", "name": "GET /mine",
                    "attributes": ["whole": 7, "part": 0.5, "yes": true, "empty": "", "none": NSNull()] as [String: Any],
                ]
                return item
            }
        }
        phone.call("\(api)/drop")
        phone.call("\(api)/keep")
        await phone.flush()
        XCTAssertEqual(phone.names, ["GET /mine"])
        XCTAssertEqual(phone.spans.first?["traceId"]?.string?.count, 32, "its ids are the SDK's")
        let attributes = phone.spans.first?["attributes"]?.array?.map { ($0["key"]?.string ?? "", $0["value"] ?? .null) } ?? []
        XCTAssertEqual(
            JSON.object(attributes),
            .object([
                ("whole", .object([("intValue", .string("7"))])), ("part", .object([("doubleValue", .double(0.5))])),
                ("yes", .object([("stringValue", .string("true"))])),
            ]))
        await phone.close()
    }

    func testTheRestIsTheSameWithTheTracesOnAndOff() async {
        func run(_ traces: Bool) async -> [String] {
            let phone = Phone(waits: traces) { $0.traces = traces }
            phone.client.screen("checkout")
            phone.client.log(.info, "charging", ["order": 7])
            phone.client.track("purchased", nil)
            _ = phone.client.captureError(NSError(domain: "x", code: 1), nil)
            phone.call("\(api)/a", status: 503)
            await phone.flush()
            XCTAssertEqual(phone.spans.count, traces ? 1 : 0)
            let queue = phone.folder.appendingPathComponent("queue/spans").path
            XCTAssertEqual(FileManager.default.fileExists(atPath: queue), traces)
            await phone.close()
            let others = phone.transport.all.filter { !["/v1/app", "/v1/traces"].contains($0.path) }
            return others.map { "\($0.method) \($0.path) \($0.items.compactMap { ($0["message"] ?? $0["type"])?.string })" }.sorted()
        }
        let on = await run(true)
        let off = await run(false)
        XCTAssertEqual(on, off)
        XCTAssertEqual(on.count, 4)
    }

    // MARK: - Why a request had no answer

    func testTheFailureComesFromTheErrorOfTheSystem() {
        let codes: [RequestFailure: [URLError.Code]] = [
            .offline: [.notConnectedToInternet, .internationalRoamingOff, .callIsActive, .dataNotAllowed],
            .dns: [.cannotFindHost, .dnsLookupFailed],
            .tls: [
                .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                .serverCertificateNotYetValid, .clientCertificateRejected, .clientCertificateRequired,
            ],
            .timeout: [.timedOut],
            .network: [.cannotConnectToHost, .networkConnectionLost, .badServerResponse, .unknown],
            .abort: [.cancelled, .userCancelledAuthentication],
        ]
        XCTAssertEqual(Set(codes.keys), Set(RequestFailure.allCases))
        for (failure, codes) in codes {
            for code in codes { XCTAssertEqual(RequestFailure(URLError(code)), failure, "\(code)") }
        }
        func other(_ domain: String, _ code: Int) -> RequestFailure { RequestFailure(NSError(domain: domain, code: code)) }
        // plain HTTP, which App Transport Security does not let out
        XCTAssertEqual(other(NSURLErrorDomain, -1022), .tls)
        XCTAssertEqual(other("kCFErrorDomainCFNetwork", -1003), .dns)
        XCTAssertEqual(other("the app's own", -1003), .network)
    }
}
