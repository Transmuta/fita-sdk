import Foundation
import XCTest

@testable import Fita

/// The object the app turned into text, through every door a text goes out by, and the cap on a log's fields. The
/// rule's cases are in `contract/redact.json`; here, the way Swift writes its own.
final class ObjectInTextTests: XCTestCase {
    private struct User: Error {
        var id = 7
        var senha = "s3cret, with a comma"
    }

    private struct WithOptional {
        var senha: String? = "s3cret, with a comma"
        var id = 7
    }

    private struct Vault {
        var token = User()
        var id = 7
    }

    private enum Login: Error {
        case loggedIn(User)
        case with(id: Int, senha: String)
    }

    private func clean(_ text: String) -> String { Redact().text(text) }

    private func started(_ transport: FakeTransport, change: (inout FitaOptions) -> Void = { _ in }) -> Client {
        let client = makeClient(transport: transport)
        client.start(key: publicKey, options: options(temporaryFolder(), change))
        return client
    }

    func testHowSwiftWritesAnObject() {
        XCTAssertEqual(clean("\(["senha": "s3 a, b"])"), #"["senha": "[redacted]"]"#)
        XCTAssertEqual(clean("\(User())"), #"User(id: 7, senha: "[redacted]")"#)
        XCTAssertEqual(clean("\(Login.with(id: 7, senha: "a, b"))"), #"with(id: 7, senha: "[redacted]")"#)
        XCTAssertTrue(clean("\(Login.loggedIn(User()))").hasSuffix(#"User(id: 7, senha: "[redacted]"))"#))
        XCTAssertEqual(clean("\((id: 7, senha: "a, b"))"), #"(id: 7, senha: "[redacted]")"#)
        XCTAssertEqual(
            clean("\(["senha": "s3", "id": 1] as KeyValuePairs<String, Any>)"),
            #"["senha": "[redacted]", "id": 1]"#)
        XCTAssertEqual(clean("senha: \(String(reflecting: "a, b"))"), #"senha: "[redacted]""#)
    }

    /// Unquoted, by the common rule, the value would only go up to the comma.
    func testAnOptionalOrAnotherTypeInTheValueLeavesWhole() {
        XCTAssertEqual(clean("\(WithOptional())"), "WithOptional(senha: [redacted], id: 7)")
        XCTAssertEqual(clean("\(Vault())"), "Vault(token: [redacted], id: 7)")
        XCTAssertEqual(clean("\(["senha": Optional("a b, c)\" d")])"), #"["senha": [redacted]]"#)
        XCTAssertEqual(clean(#"senha: Optional("a, b") ok"#), "senha: [redacted]")
        XCTAssertEqual(clean(#"senha: Optional("a") token: "b, c""#), #"senha: [redacted] token: "[redacted]""#)
        XCTAssertEqual(clean(#"{senha: Optional(Optional("a, b")), id: 7}"#), "{senha: [redacted], id: 7}")
        XCTAssertEqual(clean(#"{"senha":Optional("cut in the mi"#), #"{"senha":[redacted]"#)
        XCTAssertEqual(clean("WithOptional(senha: nil, id: 7)"), "WithOptional(senha: [redacted], id: 7)")
        XCTAssertEqual(clean("the token: Expired(yesterday)"), "the token: Expired(yesterday)", "prose stays")
    }

    /// A notification's `userInfo`.
    func testAnAnyHashableKeyIsAName() {
        let userInfo: [AnyHashable: Any] = ["token": "a, b"]
        XCTAssertEqual(clean("arrived \(userInfo)"), #"arrived [AnyHashable("token"): "[redacted]"]"#)
        XCTAssertEqual(
            clean(#"{\"x\":\"[AnyHashable(\\"token\\"): \\"a\\"]\"}"#), #"{\"x\":\"[AnyHashable(\\"token\\"): \\"[redacted]\\"]\"}"#)
        XCTAssertEqual(clean(#"Other("token"): "a""#), #"Other("token"): "a""#, "only AnyHashable")
    }

    func testThePasswordOfAnObjectLeavesThroughNoDoor() async {
        let transport = FakeTransport()
        let client = started(transport)
        let json = #"{"senha":"s3cret"}"#
        let text = "login \(User()) \(WithOptional()) \(Login.loggedIn(User())) \(["senha": "s3cret"]) \(json)"
        let fields: [String: Any] = [
            "text": text, "object": User(), "optional": WithOptional(), "enum": Login.loggedIn(User()), "tuple": (id: 7, senha: "s3cret"),
            "list": [User()], "error": Login.with(id: 7, senha: "s3cret"), text: 1,
        ]
        client.log(.info, text, fields)
        _ = client.captureError(User(), fields)
        _ = client.captureError(Login.loggedIn(User()), nil)
        _ = client.captureError(NSError(domain: "shop", code: 1, userInfo: [NSLocalizedDescriptionKey: text]), nil)
        client.track(text, fields)
        client.screen(text)
        let sent = await client.flush(timeout: 60)
        XCTAssertTrue(sent)
        XCTAssertEqual(transport.to("/v1/logs").count, 1)
        XCTAssertEqual(transport.to("/api/1/envelope").count, 3)
        XCTAssertEqual(transport.to("/v1/events").count, 1)
        for one in transport.all { XCTAssertFalse(one.body.contains("s3cret"), one.body) }
        _ = await client.close(timeout: 1)
    }

    func testTheCrashMessageIsCleanToo() async {
        let folder = temporaryFolder()
        CrashStore(folder: folder).recordUncaught(type: "NSException", value: "login \(User())", addresses: [])
        let transport = FakeTransport()
        let client = makeClient(transport: transport)
        client.start(key: publicKey, options: options(folder) { $0.captureCrashes = true })
        _ = await client.flush(timeout: 60)
        let value = transport.to("/api/1/envelope").first?.envelopeEvent?["exception"]?["values"]?.array?.last
        XCTAssertEqual(value?["value"]?.string, #"login User(id: 7, senha: "[redacted]")"#)
        _ = await client.close(timeout: 1)
    }

    /// In a list, the field's name would be lost, and the password would go out.
    func testATupleWithNamesIsAnObject() {
        XCTAssertEqual(Redact().clean(JSON.from((id: 7, senha: "x"))), .object([("id", .int(7)), ("senha", .string("[redacted]"))]))
        XCTAssertEqual(JSON.from((7, id: 8)), .object([("0", .int(7)), ("id", .int(8))]))
        XCTAssertEqual(JSON.from((7, "x")), .array([.int(7), .string("x")]))
    }

    // MARK: - The cap on fields

    func testTheLimitOf200FieldsIsOnlyForTheFieldsOfTheApp() async throws {
        for (count, through) in [(250, false), (250, true), (1000, true)] {
            let transport = FakeTransport()
            transport.flags = ["new-checkout": ("on", "")]
            let client = started(transport) { o in if through { o.beforeSend = { $0 } } }
            client.identify("u_1", email: nil, company: nil)
            _ = await client.ready(timeout: 60)
            XCTAssertTrue(client.flag("new-checkout", fallback: false))
            var fields: [String: Any] = ["logger": "app", "level": "the app's", "screen": "Cart"]
            for i in 0..<count { fields["a\(i + 1000)"] = i }
            client.log(.info, "the message", fields)
            _ = await client.flush(timeout: 60)
            let log = try XCTUnwrap(transport.to("/v1/logs").first?.items.first)
            XCTAssertEqual(log["message"]?.string, "the message")
            XCTAssertEqual(log["level"]?.string, "info")
            XCTAssertEqual(log["release"]?.string, "1.0.0")
            XCTAssertEqual(log["user_id"]?.string, "u_1")
            XCTAssertEqual(log["flag.new-checkout"]?.string, "on")
            XCTAssertEqual(log["logger"]?.string, "app")
            for name in ["dt", "service", "env", "a1199"] { XCTAssertNotNil(log[name], "\(count): \(name)") }
            XCTAssertNil(log["a1200"])
            XCTAssertEqual(log.members?.count, 200 + 10)
            _ = await client.close(timeout: 1)
        }
    }

    func testInsideAFieldTheLimitCountsEveryName() {
        let inner = JSON.object((0..<250).map { ("a\($0)", .int($0)) } + [("message", .string("the app's"))])
        let clean = Redact().cleanItem(type: "log", .object([("body", inner)]))
        XCTAssertEqual(clean["body"]?.members?.count, 200)
    }
}
