#if canImport(ObjectiveC)
import Foundation
import XCTest

@testable import Fita

/// The requests of a real `URLSession`, on a Mac and on the simulator: what becomes a span, with which ids, and why
/// there was no answer.
final class NetworkHookTests: XCTestCase {
    private var server: TinyServer!
    private var transport: FakeTransport!
    private var client: Client!
    private var folder: URL!

    override func setUp() async throws {
        server = TinyServer()
        for path in ["/ok", "/given", "/delegate", "/async", "/two"] { server.route(path, .init(status: 200, body: "{}")) }
        server.route("/fail", .init(status: 503, body: "{}"))
        var silent = TinyServer.Response(status: 200)
        silent.isSilent = true
        server.route("/silent", silent)
        transport = FakeTransport()
        folder = temporaryFolder()
    }

    override func tearDown() async throws {
        _ = await client?.close(timeout: 0.1)
        if let client { NetworkHook.follow(client) }
    }

    private func start(rate: Int = 1, _ change: (inout FitaOptions) -> Void = { _ in }) {
        transport.answer("/v1/app", .ok(Data(#"{"traces":{"sample_rate":\#(rate)}}"#.utf8)))
        client = makeClient(transport: transport)
        client.start(key: publicKey, options: options(folder, change))
        let file = folder.appendingPathComponent("app.json").path
        XCTAssertTrue(eventually { FileManager.default.fileExists(atPath: file) })
        client.waitIdle()
        NetworkHook.follow(client)
    }

    /// What was sent, in the order it began: the failed ones go in a batch of their own.
    private func spans() async -> [JSON] {
        // iOS says that the task ended after it calls whoever was waiting
        try? await Task.sleep(nanoseconds: 300_000_000)
        _ = await client.flush(timeout: 60)
        let sent = transport.to("/v1/traces").flatMap {
            $0.json?["resourceSpans"]?.array?.first?["scopeSpans"]?.array?.first?["spans"]?.array ?? []
        }
        // nanoseconds since 1970 always have the same number of digits
        return sent.sorted { ($0["startTimeUnixNano"]?.string ?? "") < ($1["startTimeUnixNano"]?.string ?? "") }
    }

    private func result(_ span: JSON?) -> String? {
        let attributes = span?["attributes"]?.array ?? []
        let value = attributes.first { ["http.response.status_code", "error.type"].contains($0["key"]?.string ?? "") }?["value"]
        return value?["intValue"]?.string ?? value?["stringValue"]?.string
    }

    private func call(_ url: String, timeout: TimeInterval = 20, cancel: Bool = false, _ header: String? = nil) async {
        var request = URLRequest(url: URL(string: url)!, timeoutInterval: timeout)
        if let header { request.setValue(header, forHTTPHeaderField: "traceparent") }
        let asked = request
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let task = URLSession(configuration: .ephemeral).dataTask(with: asked) { _, _, _ in continuation.resume() }
            task.resume()
            if cancel { DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { task.cancel() } }
        }
    }

    private func headers(_ path: String) -> [String] {
        server.requests.filter { $0.headers.contains(" \(path) ") }.compactMap { request in
            request.headers.split(whereSeparator: \.isNewline).first { $0.lowercased().hasPrefix("traceparent:") }
                .map { $0.dropFirst("traceparent:".count).trimmingCharacters(in: .whitespaces) }
        }
    }

    func testEachRequestIsOneSpanWithTheIdsOfItsHeader() async throws {
        start { $0.tracePropagationTargets = ["127.0.0.1"] }
        await call("\(server!.base)/ok")
        await call("\(server!.base)/fail")
        await call("\(server!.base)/given", "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01")
        let delegate = Delegate()
        let done = expectation(description: "the app's own delegate is still told")
        delegate.done = { done.fulfill() }
        URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            .dataTask(with: URL(string: "\(server!.base)/delegate")!).resume()
        await fulfillment(of: [done], timeout: 20)
        // only the address, and a handler
        let answered = expectation(description: "the app's own handler is still called")
        let address = URL(string: "\(server!.base)/address")!
        URLSession(configuration: .ephemeral).dataTask(with: address) { _, _, _ in answered.fulfill() }.resume()
        await fulfillment(of: [answered], timeout: 20)

        let spans = await self.spans()
        XCTAssertEqual(spans.compactMap { $0["name"]?.string }, ["GET /ok", "GET /fail", "GET /given", "GET /delegate", "GET /address"])
        XCTAssertEqual(spans.map(result), ["200", "503", "200", "200", "202"])
        for (path, span) in [("/ok", spans.first), ("/delegate", spans.dropLast().last), ("/address", spans.last)] {
            XCTAssertEqual(headers(path), ["00-\(span?["traceId"]?.string ?? "")-\(span?["spanId"]?.string ?? "")-01"], path)
        }
        XCTAssertEqual(headers("/given"), ["00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01"], "the app's own stays")
    }

    /// Every way of asking begins in `resume`, and each request is one span.
    func testAsyncUploadsAndDownloadsAreOneSpanEach() async throws {
        start { $0.tracePropagationTargets = ["127.0.0.1"] }
        let session = URLSession(configuration: .ephemeral)
        let body = Data("[1]".utf8)
        func url(_ path: String) -> URL { URL(string: "\(server!.base)/\(path)")! }
        func post(_ path: String) -> URLRequest {
            var request = URLRequest(url: url(path))
            request.httpMethod = "POST"
            return request
        }
        let (data, _) = try await session.data(for: URLRequest(url: url("async-for")))
        XCTAssertEqual(data, Data("{}".utf8), "the app gets its answer")
        _ = try await session.data(from: url("async-from"))
        _ = try await session.upload(for: post("async-upload"), from: body)
        let (file, _) = try await session.download(from: url("async-download"))
        XCTAssertEqual(try Data(contentsOf: file), Data("{}".utf8))
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            session.uploadTask(with: post("upload"), from: body) { _, _, _ in done.resume() }.resume()
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            session.downloadTask(with: url("download")) { _, _, _ in done.resume() }.resume()
        }
        do {
            _ = try await session.data(from: URL(string: "https://fita-nobody.invalid/async-dns")!)
            XCTFail("nobody answers there")
        } catch { XCTAssertEqual((error as? URLError)?.code, .cannotFindHost, "the app gets its error") }

        let spans = await self.spans()
        XCTAssertEqual(
            spans.map { "\($0["name"]?.string ?? "") \(result($0) ?? "")" }.sorted(),
            [
                "GET /async-dns dns", "GET /async-download 202", "GET /async-for 202", "GET /async-from 202", "GET /download 202",
                "POST /async-upload 202", "POST /upload 202",
            ])
        XCTAssertEqual(server.requests.first { $0.path == "/async-upload" }?.body, "[1]")
        // if a system makes one of them out of a `dataTask`, the header is the span's; no other header may go
        for span in spans {
            let path = "/" + (span["name"]?.string?.split(separator: "/").last ?? "")
            let own = "00-\(span["traceId"]?.string ?? "")-\(span["spanId"]?.string ?? "")-01"
            XCTAssertTrue(headers(path).allSatisfy { $0 == own }, path)
        }
    }

    /// The header the app puts in by itself has the ids of the span.
    func testTheHelperLinksAnAsyncRequest() async throws {
        start { $0.tracePropagationTargets = ["127.0.0.1"] }
        let url = URL(string: "\(server!.base)/helped")!
        var request = URLRequest(url: url)
        let header = try XCTUnwrap(client.traceparent(for: url))
        request.setValue(header, forHTTPHeaderField: "traceparent")
        _ = try await URLSession(configuration: .ephemeral).data(for: request)
        let spans = await self.spans()
        XCTAssertEqual(headers("/helped"), [header])
        XCTAssertEqual(spans.map { "00-\($0["traceId"]?.string ?? "")-\($0["spanId"]?.string ?? "")-01" }, [header])
    }

    /// The app's delegate, on the session and on the task, is the one it was.
    func testTheDelegateOfAnAsyncRequestIsTheApps() async throws {
        start()
        let onSession = Delegate()
        let onTask = Delegate()
        let session = URLSession(configuration: .ephemeral, delegate: onSession, delegateQueue: nil)
        _ = try await session.data(for: URLRequest(url: URL(string: "\(server!.base)/async")!), delegate: onTask)
        XCTAssertTrue(session.delegate === onSession)
        let spans = await self.spans()
        XCTAssertEqual(onTask.measured.withLock { $0 }, 1, "the one of the task is still told")
        XCTAssertEqual(spans.map(result), ["200"])
    }

    /// Another library on the same method, put before and after: both are called, and taking ours out leaves theirs.
    func testAnotherLibraryOnTheSameMethod() async throws {
        let calls = Locked((under: 0, over: 0))
        let selector = #selector(URLSessionTask.resume)
        let types = NetworkHook.resumeClasses
        XCTAssertFalse(types.isEmpty)
        func library(_ count: @escaping @Sendable () -> Void) -> [Swizzle] {
            types.compactMap { type in
                Swizzle(type, selector) { before in
                    let original = unsafeBitCast(before, to: (@convention(c) (AnyObject, Selector) -> Void).self)
                    let block: @convention(block) (AnyObject) -> Void = { task in
                        count()
                        original(task, selector)
                    }
                    return block
                }
            }
        }
        let under = library { calls.withLock { $0.under += 1 } }
        start()
        let over = library { calls.withLock { $0.over += 1 } }
        let url = URL(string: "\(server!.base)/async")!
        _ = try await URLSession(configuration: .ephemeral).data(from: url)
        let spans = await self.spans()
        XCTAssertEqual(spans.count, 1)
        let before = calls.withLock { $0 }
        XCTAssertGreaterThan(before.under, 0)
        XCTAssertGreaterThan(before.over, 0)

        // ours cannot leave from under theirs: it stays, and only passes the call on
        client.consent(false)
        NetworkHook.follow(client)
        _ = try await URLSession(configuration: .ephemeral).data(from: url)
        let after = calls.withLock { $0 }
        XCTAssertGreaterThan(after.under, before.under)
        XCTAssertGreaterThan(after.over, before.over)
        for swizzle in over { XCTAssertTrue(swizzle.undo()) }
        // now it can
        NetworkHook.follow(client)
        for swizzle in under { XCTAssertTrue(swizzle.undo()) }
    }

    /// With its real transport: the question, the logs and the traces themselves.
    func testTheSDKsOwnRequestsAreNotSpans() async {
        for path in ["/v1/app?key=\(publicKey)"] {
            server.route(path, .init(status: 200, body: #"{"traces":{"sample_rate":1}}"#))
        }
        var o = options(folder)
        o.host = server.base
        client = makeClient { $0.transport = URLSessionTransport(timeout: 20) }
        client.start(key: publicKey, options: o)
        NetworkHook.follow(client)
        client.log(.info, "x", nil)
        let file = folder.appendingPathComponent("app.json").path
        XCTAssertTrue(eventually { FileManager.default.fileExists(atPath: file) })
        await call("https://fita-nobody.invalid/app")
        try? await Task.sleep(nanoseconds: 300_000_000)
        for _ in 0..<2 { _ = await client.flush(timeout: 60) }
        XCTAssertTrue(server.requests.contains { $0.path == "/v1/logs" })
        let bodies = server.requests.filter { $0.path == "/v1/traces" }.map(\.body)
        XCTAssertEqual(bodies.count, 1)
        XCTAssertTrue(bodies.first?.contains("GET /app") ?? false)
        XCTAssertFalse(bodies.joined().contains("/v1/"))
    }

    /// The time would count the pause.
    func testATaskPausedInTheMiddleIsNoSpan() async {
        start()
        let task = URLSession(configuration: .ephemeral).downloadTask(with: URL(string: "\(server!.base)/silent")!)
        task.resume()
        try? await Task.sleep(nanoseconds: 300_000_000)
        task.suspend()
        try? await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        let spans = await self.spans()
        XCTAssertEqual(spans, [])
    }

    func testWhyThereWasNoAnswer() async {
        start()
        await call("https://fita-nobody.invalid/dns")
        await call("http://127.0.0.1:1/refused")
        await call("\(server!.base)/silent", timeout: 1)
        await call("\(server!.base)/silent", cancel: true)
        // plain HTTP inside TLS: the handshake fails
        await call("\(server!.base.replacingOccurrences(of: "http:", with: "https:"))/tls", timeout: 5)
        let spans = await self.spans()
        XCTAssertEqual(spans.count, 5)
        XCTAssertEqual(spans.prefix(4).map(result), ["dns", "network", "timeout", "abort"])
        // the test server does not know TLS: iOS may tire of waiting before it calls it a failure
        XCTAssertTrue(["tls", "network", "timeout"].contains(result(spans.last) ?? ""), result(spans.last) ?? "none")
    }

    /// One created and never sent is not a request.
    func testATaskThatNeverGoesOutIsNoSpan() async {
        start()
        let task = URLSession.shared.dataTask(with: URL(string: "\(server!.base)/ok")!)
        task.cancel()
        let spans = await self.spans()
        XCTAssertEqual(spans, [])
    }

    func testOffInFitaTheMethodsAreTheAppsAgain() async {
        let creation = NSSelectorFromString("dataTaskWithRequest:completionHandler:")
        let types = NetworkHook.resumeClasses
        func now() -> [IMP?] {
            [class_getInstanceMethod(URLSession.self, creation).map(method_getImplementation)]
                + types.map { class_getInstanceMethod($0, #selector(URLSessionTask.resume)).map(method_getImplementation) }
        }
        let before = now()
        start { $0.tracePropagationTargets = ["127.0.0.1"] }
        for (new, old) in zip(now(), before) { XCTAssertNotEqual(new, old) }
        client.consent(false)
        NetworkHook.follow(client)
        XCTAssertEqual(Array(now().dropFirst()), Array(before.dropFirst()), "without the traces, only the header is left")
        XCTAssertNotEqual(now().first, before.first)
        client.consent(true)
        NetworkHook.follow(client)
        for (new, old) in zip(now(), before) { XCTAssertNotEqual(new, old) }
        _ = await client.close(timeout: 0.1)
        NetworkHook.follow(client)
        XCTAssertEqual(now(), before)
    }
}

private final class Delegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    var done: (() -> Void)?
    let measured = Locked(0)

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        measured.withLock { $0 += 1 }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) { done?() }
}
#endif
