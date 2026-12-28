import Foundation
import XCTest

@testable import Fita

/// The cases in `contract/`, read from the file, which every Fita SDK has to pass.
final class ContractTests: XCTestCase {
    /// The cases of a list, in the version 2 of the rule: the ones it replaces are gone, and its own come at the end.
    private func redactCases(_ list: String) throws -> [JSON] {
        let file = try contract("redact.json")
        let gone = file["v2"]?["replaces"]?.array ?? []
        let kept = (file[list]?.array ?? []).filter { item in !gone.contains { $0 == item["name"] } }
        let new = file["v2"]?[list]?.array ?? []
        XCTAssertFalse(new.isEmpty, list)
        return kept + new
    }

    func testRedactText() throws {
        let cases = try redactCases("text")
        XCTAssertFalse(cases.isEmpty)
        for item in cases {
            let input = item["input"]?.string ?? ""
            var policy = policy(item["options"])
            if let patterns = item["patterns"]?.bool { policy = Redact(FitaRedact(patterns: patterns)) }
            XCTAssertEqual(policy.text(input), item["expected"]?.string, item["name"]?.string ?? input)
        }
    }

    /// The object the app turned into text: going over the already redacted text again changes nothing.
    func testRedactObjects() throws {
        let cases = try redactCases("objects")
        XCTAssertGreaterThanOrEqual(cases.count, 46)
        for item in cases {
            let name = item["name"]?.string ?? ""
            let policy = policy(item["options"])
            let clean = policy.text(item["input"]?.string ?? "")
            XCTAssertEqual(clean, item["expected"]?.string, name)
            XCTAssertEqual(policy.text(clean), clean, "\(name), again")
        }
    }

    private func policy(_ o: JSON?) -> Redact {
        var options = FitaRedact()
        for field in o?["fields"]?.array ?? [] {
            if let text = field.string { options.fields.append(text) }
            if let regex = field["regex"]?.string { options.expressions.append(regex) }
        }
        options.allow = (o?["allow"]?.array ?? []).compactMap(\.string)
        options.patterns = o?["patterns"]?.bool ?? true
        return Redact(options)
    }

    /// The text comes from outside: an expression that backtracks would stop the app for seconds with 33 KB.
    func testRedactCost() throws {
        let file = try contract("redact.json")
        let limit = try XCTUnwrap(file["cost_max_ms"]?.number)
        let cases = (file["cost"]?.array ?? []) + (file["objects_cost"]?.array ?? [])
        XCTAssertGreaterThanOrEqual(cases.count, 20)
        try checkCost(cases, limit, Redact())
    }

    /// The texts of `cost`, each within the limit (the best time of three).
    private func checkCost(_ cases: [JSON], _ limit: Double, _ policy: Redact) throws {
        func join(_ pieces: JSON?) -> String {
            (pieces?.array ?? []).map { piece in
                String(repeating: piece.array?.first?.string ?? "", count: Int(piece.array?.last?.number ?? 0))
            }.joined()
        }
        for item in cases {
            let name = item["name"]?.string ?? ""
            let input = join(item["input"])
            let expected = join(item["expected"])
            var best = Double.infinity
            for _ in 0..<3 {
                let start = DispatchTime.now().uptimeNanoseconds
                let got = policy.text(input)
                best = min(best, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                XCTAssertTrue(got == expected, "\(name): \(got.prefix(80))")
            }
            XCTAssertLessThan(best, limit, name)
        }
    }

    /// The password of an address and the row a database quotes: no option lets them through, and going over the text
    /// again changes nothing.
    func testDriverText() throws {
        let file = try contract("driver_text.json")
        let passwords = file["passwords"]?.array ?? []
        let rows = file["rows"]?.array ?? []
        XCTAssertGreaterThanOrEqual(passwords.count, 17)
        XCTAssertGreaterThanOrEqual(rows.count, 87)
        let statements = file["statements"]?.array ?? []
        XCTAssertGreaterThanOrEqual(statements.count, 50)
        let policy = Redact(FitaRedact(allow: ["password"], patterns: false))
        for item in passwords + rows + statements {
            let name = item["name"]?.string ?? ""
            let expected = try XCTUnwrap(item["expected"]?.string)
            XCTAssertEqual(policy.text(try XCTUnwrap(item["input"]?.string)), expected, name)
            XCTAssertEqual(policy.text(expected), expected, "\(name), again")
        }
        let cost = file["cost"]?.array ?? []
        XCTAssertGreaterThanOrEqual(cost.count, 17)
        try checkCost(cost, try XCTUnwrap(file["cost_max_ms"]?.number), policy)
    }

    func testRedactFields() throws {
        let cases = try redactCases("fields")
        XCTAssertFalse(cases.isEmpty)
        for item in cases {
            let name = item["name"]?.string ?? ""
            let policy = policy(item["options"])
            XCTAssertEqual(policy.clean(item["input"]!), item["expected"]!, name)
            XCTAssertEqual(policy.released, (item["released"]?.array ?? []).compactMap(\.string), name)
        }
    }

    func testRedactLimits() throws {
        let cases = try contract("redact.json")["limits"]?.array ?? []
        XCTAssertFalse(cases.isEmpty)
        for item in cases {
            XCTAssertEqual(Redact().clean(item["input"]!), item["expected"]!, item["name"]?.string ?? "")
        }
    }

    func testRedactIds() throws {
        let cases = try contract("redact.json")["ids"]?.array ?? []
        XCTAssertFalse(cases.isEmpty)
        for item in cases {
            let result = Redact().cleanItem(type: item["type"]?.string ?? "", item["input"]!)
            XCTAssertEqual(result, item["expected"]!, item["name"]?.string ?? "")
        }
    }

    func testTraceparentCarriesTheDeviceMark() throws {
        let mark = try XCTUnwrap(contract("browser.json")["span_id_prefix"]?.string)
        let client = makeClient(transport: FakeTransport())
        client.start(key: publicKey, options: options(temporaryFolder()) { $0.tracePropagationTargets = ["api.shop.example"] })
        var ids = Set<String>()
        for _ in 0..<20 {
            let header = try XCTUnwrap(client.traceparent(for: URL(string: "https://api.shop.example/orders")!))
            XCTAssertNotNil(
                header.range(of: "^00-[0-9a-f]{32}-\(mark)[0-9a-f]{8}-01$", options: .regularExpression), header)
            ids.insert(String(header.split(separator: "-")[2]))
        }
        XCTAssertEqual(ids.count, 20, "the rest of the id is random")
    }

    /// Swift cuts by character and replaces the invalid piece by itself: only the cases of text already split.
    func testBrokenTextLeavesAsValidUnicode() async throws {
        let cases = try contract("text.json")["broken"]?.array ?? []
        XCTAssertFalse(cases.isEmpty)
        for item in cases {
            let name = item["name"]?.string ?? ""
            let units = { (key: String) in item[key]?.array?.compactMap { $0.number.map(Int.init) } }
            let text: String
            if let utf16 = units("utf16") {
                text = String(decoding: utf16.map(UInt16.init), as: UTF16.self)
            } else {
                text = String(decoding: try XCTUnwrap(units("utf8")).map(UInt8.init), as: UTF8.self)
            }
            let expected = try XCTUnwrap(item["expected"])
            let transport = FakeTransport()
            let client = makeClient(transport: transport)
            client.start(key: publicKey, options: options(temporaryFolder()))
            client.log(.info, text, [text: text])
            let sent = await client.flush(timeout: 60)
            XCTAssertTrue(sent, name)
            let log = transport.to("/v1/logs").first?.json?.array?.first
            XCTAssertEqual(log?["message"], expected, name)
            XCTAssertEqual(log?[expected.string ?? ""], expected, name)
        }
    }

    /// The start of the UUID is 16 digits that pass Luhn, like a card.
    func testTheImageIdIsNotACard() {
        let id = "41111111-1111-1111-abcd-abcdefabcdef"
        func images(_ list: [JSON]) -> JSON { .object([("debug_meta", .object([("images", .array(list))]))]) }
        let mine: JSON = .object([("debug_id", .string(id)), ("code_file", .string("/4111111111111111/Shop"))])
        let odd: JSON = .object([("debug_id", .string("cpf 529.982.247-25"))])
        XCTAssertEqual(
            Redact().cleanItem(type: "error", images([mine, odd])),
            images([
                .object([("debug_id", .string(id)), ("code_file", .string("/[redacted]/Shop"))]),
                .object([("debug_id", .string("cpf [redacted]"))]),
            ])
        )
    }

    func testKeys() throws {
        let file = try contract("keys.json")
        for item in file["keys"]?.array ?? [] {
            let input = item["input"]?.string ?? ""
            let expected = item["expected"]!
            switch Key.parse(input) {
            case .success(let key):
                XCTAssertNil(expected["error"], "\(input) should be rejected")
                XCTAssertEqual(key.value, expected["value"]?.string, input)
                XCTAssertEqual(key.region, expected["region"]?.string, input)
                XCTAssertEqual(key.kind == .secret ? "secret" : "public", expected["kind"]?.string, input)
            case .failure:
                XCTAssertEqual(expected["error"], .bool(true), "\(input) should pass")
            }
        }
        for item in file["hosts"]?.array ?? [] {
            let input = item["input"]?.string ?? ""
            XCTAssertEqual(Key.safeHost(input), item["expected"]?.string, input)
        }
        for item in file["regions"]?.array ?? [] {
            XCTAssertEqual(Key.regionHost(item["region"]?.string ?? ""), item["expected"]?.string)
        }
    }

    func testErrorChains() throws {
        let cases = try contract("errors.json")["chains"]?.array ?? []
        XCTAssertFalse(cases.isEmpty)
        for item in cases {
            let chain = item["chain"]?.array ?? []
            XCTAssertEqual(ErrorReport.ordered(chain), item["expected"]?.array ?? [], item["name"]?.string ?? "")

            // and the same chain made of real errors, linked by NSUnderlyingErrorKey
            var error: NSError?
            for link in chain.reversed() {
                var info: [String: Any] = [NSLocalizedDescriptionKey: link["value"]?.string ?? ""]
                if let error { info[NSUnderlyingErrorKey] = error }
                error = NSError(domain: link["type"]?.string ?? "", code: 0, userInfo: info)
            }
            guard let error else { continue }
            let values = ErrorReport.values(error, addresses: [], images: [], handled: true, mechanism: "generic")
            XCTAssertEqual(values.map { $0["value"]?.string }, (item["expected"]?.array ?? []).map { $0["value"]?.string })
        }
    }

    func testEnvelopes() throws {
        let cases = try contract("errors.json")["envelopes"]?.array ?? []
        XCTAssertFalse(cases.isEmpty)
        for item in cases {
            let event = item["event"]!
            let id = event["event_id"]?.string ?? ""
            let text = ErrorReport.envelope(event, eventId: id, sdk: Client.sdk)
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            XCTAssertEqual(lines.count, 4)
            let header = JSON.parse(String(lines[1]))
            XCTAssertEqual(header?["type"]?.string, "event")
            XCTAssertEqual(header?["length"]?.number, item["expected_length"]?.number)
            XCTAssertEqual(lines[2].utf8.count, Int(item["expected_length"]?.number ?? -1))
            XCTAssertEqual(JSON.parse(String(lines[0]))?["event_id"]?.string, id)
        }
    }
}
