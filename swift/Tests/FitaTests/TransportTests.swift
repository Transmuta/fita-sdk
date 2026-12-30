import Foundation
import XCTest

@_spi(Testing) @testable import Fita

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// A minimal HTTP server, on a free port of the machine itself, for the real sending.
final class TinyServer: @unchecked Sendable {
    struct Response {
        var status: Int
        var headers: [String: String] = [:]
        var body = ""
        /// The request arrives, and nobody answers.
        var isSilent = false
    }

    private let fd: Int32
    let port: UInt16
    private let lock = NSLock()
    private var routes: [String: Response] = [:]
    private var seen: [(path: String, headers: String, body: String)] = []

    init() {
        #if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        self.fd = fd
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        listen(fd, 16)
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(fd, $0, &length) }
        }
        self.port = UInt16(bigEndian: bound.sin_port)
        let thread = Thread { [self] in self.serve() }
        thread.start()
    }

    func route(_ path: String, _ response: Response) {
        lock.lock()
        routes[path] = response
        lock.unlock()
    }

    var requests: [(path: String, headers: String, body: String)] {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }

    var base: String { "http://127.0.0.1:\(port)" }

    private func serve() {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 { return }
            var data = [UInt8]()
            var buffer = [UInt8](repeating: 0, count: 65536)
            var headerEnd: Int?
            var length = 0
            while true {
                let n = read(client, &buffer, buffer.count)
                if n <= 0 { break }
                data.append(contentsOf: buffer[0..<n])
                if headerEnd == nil, let range = String(decoding: data, as: UTF8.self).range(of: "\r\n\r\n") {
                    let head = String(decoding: data, as: UTF8.self)[..<range.lowerBound]
                    headerEnd = head.utf8.count + 4
                    for line in head.split(separator: "\r\n") where line.lowercased().hasPrefix("content-length:") {
                        length = Int(line.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) ?? 0
                    }
                }
                if let headerEnd, data.count >= headerEnd + length { break }
            }
            let text = String(decoding: data, as: UTF8.self)
            let head = text.components(separatedBy: "\r\n\r\n").first ?? ""
            let path = head.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let body = headerEnd.map { String(decoding: data.dropFirst($0), as: UTF8.self) } ?? ""
            lock.lock()
            seen.append((path, head, body))
            let response = routes[path] ?? Response(status: 202, body: "{}")
            lock.unlock()
            if response.isSilent { continue }
            var out = "HTTP/1.1 \(response.status) X\r\nContent-Length: \(response.body.utf8.count)\r\nConnection: close\r\n"
            for (name, value) in response.headers { out += "\(name): \(value)\r\n" }
            out += "\r\n" + response.body
            let bytes = Array(out.utf8)
            _ = bytes.withUnsafeBytes { write(client, $0.baseAddress, bytes.count) }
            close(client)
        }
    }
}

final class TransportTests: XCTestCase {
    private func send(_ transport: URLSessionTransport, _ url: String) -> SendResult {
        let done = expectation(description: "request")
        let box = ResultBox()
        transport.send(Outgoing(url: URL(string: url)!, headers: ["Authorization": "Bearer x"], body: Data("[1]".utf8))) {
            box.value = $0
            done.fulfill()
        }
        wait(for: [done], timeout: 15)
        return box.value ?? .retry(after: nil)
    }

    private final class ResultBox: @unchecked Sendable {
        var value: SendResult?
    }

    func testAnswers() {
        let server = TinyServer()
        server.route("/redirects", .init(status: 302, headers: ["Location": "/destination"]))
        server.route("/busy", .init(status: 503, headers: ["Retry-After": "7"]))
        server.route("/rejects", .init(status: 401, body: #"{"error":{"code":"invalid_key"}}"#))
        server.route("/limited", .init(status: 429))
        let transport = URLSessionTransport(timeout: 5)

        XCTAssertEqual(send(transport, server.base + "/v1/logs"), .ok(Data("{}".utf8)))
        XCTAssertEqual(server.requests.first?.body, "[1]")
        XCTAssertTrue(server.requests.first?.headers.lowercased().contains("authorization: bearer x") ?? false)

        XCTAssertEqual(send(transport, server.base + "/redirects"), .refused(status: 302, code: "redirect"))
        XCTAssertFalse(server.requests.contains { $0.path == "/destination" }, "the redirect is not followed")

        XCTAssertEqual(send(transport, server.base + "/busy"), .retry(after: 7))
        XCTAssertEqual(send(transport, server.base + "/limited"), .retry(after: nil))
        XCTAssertEqual(send(transport, server.base + "/rejects"), .refused(status: 401, code: "invalid_key"))
    }

    /// The question of the device traces is a `GET`, without a body.
    func testAGetHasNoBody() {
        let server = TinyServer()
        server.route("/v1/app?key=x", .init(status: 200, body: #"{"traces":{"sample_rate":1}}"#))
        let done = expectation(description: "request")
        let box = ResultBox()
        var request = Outgoing(url: URL(string: server.base + "/v1/app?key=x")!, headers: [:], body: Data())
        request.method = "GET"
        URLSessionTransport(timeout: 5).send(request) {
            box.value = $0
            done.fulfill()
        }
        wait(for: [done], timeout: 15)
        XCTAssertEqual(box.value, .ok(Data(#"{"traces":{"sample_rate":1}}"#.utf8)))
        XCTAssertTrue(server.requests.first?.headers.hasPrefix("GET ") ?? false)
        XCTAssertEqual(server.requests.first?.body, "")
    }

    func testNoServerIsRetry() {
        XCTAssertEqual(send(URLSessionTransport(timeout: 2), "http://127.0.0.1:9/v1/logs"), .retry(after: nil))
    }

    func testRetryAfterAsDateAndCap() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(URLSessionTransport.retryAfter("Fri, 15 Jan 2027 08:00:10 GMT", now: now), 10)
        XCTAssertEqual(URLSessionTransport.retryAfter("99999", now: now), 300)
        XCTAssertNil(URLSessionTransport.retryAfter("-1", now: now))
        for nonsense in ["soon", "", "inf", "nan", "1e999"] { XCTAssertNil(URLSessionTransport.retryAfter(nonsense, now: now), nonsense) }
        XCTAssertNil(URLSessionTransport.retryAfter(nil, now: now))
        XCTAssertEqual(URLSessionTransport.retryAfter("1e300", now: now), 300)
    }
}

/// `Fita` as the app uses it, over the real network. There is one per process: only this test turns it on.
final class PublicApiTests: XCTestCase {
    private struct Failed: Error {}

    func testThePublicCallsBeforeDuringAndAfter() async throws {
        // before start, each call answers right away and nothing happens
        Fita.info("too early")
        XCTAssertNil(Fita.captureError(Failed()))
        XCTAssertTrue(Fita.flag("a", fallback: true))
        XCTAssertEqual(Fita.variant("a", fallback: "x"), "x")
        Fita.recordUncaughtException(type: "x", reason: "y")
        var answer = await Fita.ready(timeout: 0.1)
        XCTAssertFalse(answer)
        answer = await Fita.flush(timeout: 0.1)
        XCTAssertTrue(answer)
        answer = await Fita.close(timeout: 0.1)
        XCTAssertTrue(answer)

        let server = TinyServer()
        server.route("/v1/flags", .init(status: 200, body: #"{"flags":{"a":{"variant":"on","value":"7"}}}"#))
        let folder = temporaryFolder()
        Fita.start(key: publicKey) { o in
            o.host = server.base
            o.directory = folder
            o.release = "1.0.0"
            o.logLevel = .debug
            o.captureCrashes = false
            o.tracePropagationTargets = ["https://api.shop.example/v1"]
        }
        answer = await Fita.ready(timeout: 60)
        XCTAssertTrue(answer)
        XCTAssertTrue(Fita.flag("a", fallback: false))
        XCTAssertEqual(Fita.variant("a", fallback: "x"), "7")
        Fita.identify("u_1", email: "ana@example.com")
        Fita.debug("one", ["n": 1])
        Fita.info("two")
        Fita.warn("three")
        Fita.error("four")
        FitaBridge.log(level: .info, message: "five", fields: nil, logger: "shop")
        Fita.track("purchased", ["revenue": 129.9])
        Fita.screen("checkout")
        XCTAssertNotNil(Fita.traceparent(for: URL(string: "https://api.shop.example/v1/orders")!))
        for other in ["https://api.shop.example/v2", "https://another.example/", server.base + "/v1/logs"] {
            XCTAssertNil(Fita.traceparent(for: URL(string: other)!), other)
        }
        XCTAssertEqual(Fita.captureError(Failed(), ["order": 1])?.count, 32)
        Fita.consent(true)
        // whoever comes later does not change the configuration
        Fita.start(key: secretKey, options: FitaOptions())
        FitaBridge.start(key: publicKey)
        answer = await Fita.flush(timeout: 60)
        XCTAssertTrue(answer)
        FitaBridge.scope(userId: nil, flags: [:], screen: nil)
        answer = await Fita.close(timeout: 60)
        XCTAssertTrue(answer)

        func items(_ path: String) -> [JSON] {
            server.requests.filter { $0.path == path }.compactMap { JSON.parse($0.body)?.array }.flatMap { $0 }
        }
        let logs = items("/v1/logs").sorted { ($0["dt"]?.string ?? "") < ($1["dt"]?.string ?? "") }
        XCTAssertEqual(Set(logs.compactMap { $0["message"]?.string }), ["one", "two", "three", "four", "five"])
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: logs.map { ($0["message"]?.string ?? "", $0["level"]?.string ?? "") }),
            ["one": "debug", "two": "info", "three": "warn", "four": "error", "five": "info"])
        XCTAssertEqual(logs.first { $0["message"]?.string == "five" }?["logger"]?.string, "shop")
        XCTAssertEqual(Set(items("/v1/events").compactMap { $0["type"]?.string }), ["exposure", "identify", "event", "pageview"])
        XCTAssertEqual(server.requests.filter { $0.path == "/api/1/envelope/" }.count, 1)
    }
}

/// A Fita that receives and never answers, and one that is unreachable, over the real network.
final class MuteTests: XCTestCase {
    /// A port that accepts the connection (the system does it by itself) and never reads or answers.
    private func mutePort() -> (fd: Int32, port: UInt16) {
        #if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                // with the module in front: on macOS, a bare `bind` is read as the method of the pointer itself
                #if canImport(Darwin)
                _ = Darwin.bind(fd, $0, length)
                #else
                _ = Glibc.bind(fd, $0, length)
                #endif
                _ = getsockname(fd, $0, &length)
            }
        }
        listen(fd, 64)
        return (fd, UInt16(bigEndian: address.sin_port))
    }

    private func took(_ body: () async -> Void) async -> TimeInterval {
        let start = DispatchTime.now().uptimeNanoseconds
        await body()
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
    }

    func testTheAppWaitsForNothing() async {
        let mute = mutePort()
        defer { close(mute.fd) }
        // half of the 10 s the SDK gives the network: whoever waits for it goes over, and a slow machine does not
        let limit: TimeInterval = 5
        for port in [mute.port, 1] {
            let folder = temporaryFolder()
            var deps = Client.Dependencies()
            deps.console = { _ in }
            deps.platform = false
            deps.environment = [:]
            let client = Client(deps)
            let start = await took {
                client.start(key: publicKey, options: options(folder) { $0.host = "http://127.0.0.1:\(port)" })
            }
            XCTAssertLessThan(start, limit, "the launch")
            let calls = await took {
                for i in 0..<200 {
                    XCTAssertTrue(client.flag("new-checkout", fallback: true))
                    client.log(.info, "charging", ["i": i])
                    client.track("purchased", ["i": i])
                }
                client.identify("u_1", email: nil, company: nil)
                _ = client.captureError(NSError(domain: "x", code: 1), nil)
            }
            XCTAssertLessThan(calls, limit, "the calls")
            for (name, wait) in [("ready", client.ready), ("flush", client.flush), ("close", client.close)] {
                var answer = true
                let time = await took { answer = await wait(0.3) }
                XCTAssertFalse(answer, name)
                XCTAssertLessThan(time, limit, name)
            }
            let saved = folder.appendingPathComponent("queue/errors").path
            XCTAssertFalse(((try? FileManager.default.contentsOfDirectory(atPath: saved)) ?? []).isEmpty, "the error stayed on the device")
        }
    }

    /// After `close`, nothing else goes out: what was left waits for the next launch.
    func testNothingLeavesAfterClose() async throws {
        let transport = FakeTransport()
        transport.answer("/v1/logs", .retry(after: 0.05))
        let client = makeClient(transport: transport)
        client.start(key: publicKey, options: options(temporaryFolder()))
        client.log(.info, "stays for later", nil)
        let done = await client.close(timeout: 0.3)
        XCTAssertFalse(done)
        client.waitIdle()
        let sent = transport.to("/v1/logs").count
        XCTAssertGreaterThan(sent, 0)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertLessThanOrEqual(transport.to("/v1/logs").count, sent + 1, "what was already going out may have gone")
    }
}
