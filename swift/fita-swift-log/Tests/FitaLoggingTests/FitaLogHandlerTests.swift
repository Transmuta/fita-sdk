import Foundation
import Logging
import XCTest

@testable import Fita
@testable import FitaLogging

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

final class FitaLogHandlerTests: XCTestCase {
    private struct User: CustomStringConvertible, Sendable {
        var description: String { #"User(id: 7, senha: "must-not-leak")"# }
    }

    func testLevelsAndMetadata() {
        XCTAssertEqual(FitaLogHandler.level(.trace), .debug)
        XCTAssertEqual(FitaLogHandler.level(.notice), .info)
        XCTAssertEqual(FitaLogHandler.level(.warning), .warn)
        XCTAssertEqual(FitaLogHandler.level(.critical), .error)
        let plain = FitaLogHandler.plain(.dictionary(["a": .array([.string("x"), .stringConvertible(7)])]))
        XCTAssertEqual(JSON.from(plain).text, #"{"a":["x","7"]}"#)
        let error = NSError(domain: "Card", code: 3, userInfo: [NSLocalizedDescriptionKey: "refused", "request": "must-not-leak"])
        let logged = JSON.from(FitaLogHandler.plain(.stringConvertible(error)))
        XCTAssertEqual(logged.text, #"{"type":"Card 3","message":"refused","code":3}"#)
    }

    func testSendsThroughFita() async throws {
        let server = TinyServer()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("fita-log-\(UUID().uuidString)")
        Fita.start(key: "fita_br_pub_test1234567890") { o in
            o.host = server.base
            o.directory = folder
            o.captureCrashes = false
            o.release = "1.0.0"
        }
        var logger = Logger(label: "shop.orders") { label in Fita.logHandler(label: label) }
        logger[metadataKey: "shop"] = "downtown"
        logger.info("order 88231 confirmed", metadata: ["senha": "must-not-leak", "order": "88231"])
        logger.debug("does not go out: below Fita's level")
        // with the same name, the call's metadata wins; then, the provider's; then, the fixed one
        let provider = Logger.MetadataProvider { ["a": "provider", "b": "provider"] }
        var provided = Logger(label: "shop.register") { FitaLogHandler(label: $0, metadataProvider: provider) }
        provided[metadataKey: "a"] = "fixed"
        provided[metadataKey: "c"] = "fixed"
        XCTAssertEqual(provided[metadataKey: "c"], "fixed")
        provided.warning("register open", metadata: ["b": "call"])
        // the object turned into text, in the message and in the metadata
        let user = User()
        logger.notice("login \(user)", metadata: ["user": .stringConvertible(user), "text": "\(["senha": "must-not-leak"])"])
        let sent = await Fita.close(timeout: 60)
        XCTAssertTrue(sent)
        let logs = server.requests.filter { $0.path == "/v1/logs" }.compactMap { JSON.parse($0.body)?.array }.flatMap { $0 }
        XCTAssertEqual(logs.count, 3)
        let login = logs.first { $0["message"]?.string?.hasPrefix("login") ?? false }
        XCTAssertEqual(login?["message"]?.string, #"login User(id: 7, senha: "[redacted]")"#)
        XCTAssertEqual(login?["user"]?.string, #"User(id: 7, senha: "[redacted]")"#)
        XCTAssertEqual(login?["text"]?.string, #"["senha": "[redacted]"]"#)
        for request in server.requests { XCTAssertFalse(request.body.contains("must-not-leak"), request.path) }
        let opened = logs.first { $0["message"]?.string == "register open" }
        XCTAssertEqual(["a", "b", "c"].map { opened?[$0]?.string }, ["provider", "call", "fixed"])
        let log = try XCTUnwrap(logs.first { $0["message"]?.string == "order 88231 confirmed" })
        XCTAssertEqual(log["logger"]?.string, "shop.orders")
        XCTAssertEqual(log["shop"]?.string, "downtown")
        XCTAssertEqual(log["senha"]?.string, "[redacted]")
        XCTAssertEqual(log["level"]?.string, "info")
    }
}

/// A minimal HTTP server, on a free port of the machine itself, for the real sending.
final class TinyServer: @unchecked Sendable {
    struct Response {
        var status: Int
        var headers: [String: String] = [:]
        var body = ""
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
            var out = "HTTP/1.1 \(response.status) X\r\nContent-Length: \(response.body.utf8.count)\r\nConnection: close\r\n"
            for (name, value) in response.headers { out += "\(name): \(value)\r\n" }
            out += "\r\n" + response.body
            let bytes = Array(out.utf8)
            _ = bytes.withUnsafeBytes { write(client, $0.baseAddress, bytes.count) }
            close(client)
        }
    }
}
