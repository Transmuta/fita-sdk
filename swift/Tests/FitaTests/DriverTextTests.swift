import Foundation
import XCTest

@testable import Fita

/// The password of a connection address and the row a database quotes, by each door a text goes out. The sentences are
/// in `contract/driver_text.json`.
final class DriverTextTests: XCTestCase {
    private struct Failed: LocalizedError, CustomNSError {
        let text: String
        var cause: Error?
        var errorDescription: String? { text }
        var errorUserInfo: [String: Any] { cause.map { [NSUnderlyingErrorKey: $0] } ?? [:] }
    }

    private let text = "failed at postgres://shop:password@db.example:5432/shop: Key (email)=(ana@example.com) already exists."
    private let clean = "failed at postgres://shop:[redacted]@db.example:5432/shop: Key (email)=([redacted]) already exists."

    /// No option lets it through.
    private func sent(_ body: (Client) -> Void) async -> FakeTransport {
        let transport = FakeTransport()
        let client = makeClient(transport: transport)
        client.start(key: publicKey, options: options(temporaryFolder()) { $0.redact = FitaRedact(allow: ["password"], patterns: false) })
        body(client)
        _ = await client.flush(timeout: 60)
        XCTAssertFalse(transport.all.isEmpty)
        for one in transport.all {
            XCTAssertFalse(one.body.contains(":password@"), one.body)
            XCTAssertFalse(one.body.contains("ana@example.com"), one.body)
        }
        _ = await client.close(timeout: 1)
        return transport
    }

    func testALogItsFieldsAndTheirNames() async {
        let transport = await sent { client in
            client.log(.info, text, ["note": text, "all": [["deep": text]], text: 1])
            client.track("saved", ["note": text])
        }
        let log = transport.to("/v1/logs").first?.items.first
        XCTAssertEqual(log?["message"]?.string, clean)
        XCTAssertEqual(log?["note"]?.string, clean)
        XCTAssertEqual(log?["all"]?.array?.first?["deep"]?.string, clean)
        XCTAssertNotNil(log?[clean])
    }

    func testAnErrorItsCauseAndItsFields() async {
        let transport = await sent { client in
            _ = client.captureError(Failed(text: text, cause: Failed(text: text)), ["note": text])
            client.log(.error, "not saved", ["error": Failed(text: text, cause: Failed(text: text))])
        }
        let event = transport.to("/api/1/envelope").first?.envelopeEvent
        XCTAssertEqual(event?["exception"]?["values"]?.array?.map { $0["value"]?.string }, [clean, clean])
        XCTAssertEqual(event?["extra"]?["note"]?.string, clean)
        let error = transport.to("/v1/logs").first?.items.first?["error"]
        XCTAssertEqual(error?["message"]?.string, clean)
        XCTAssertEqual(error?["cause"]?["message"]?.string, clean)
    }

    /// GRDB's error, written by the app in a text of its own.
    func testTheQueryOfGRDB() {
        let message = "SQLite error 19: UNIQUE constraint failed: user.email"
        let query = " - while executing `INSERT INTO user VALUES (?)` with arguments [\"ana@example.com\"]"
        XCTAssertEqual(Redact().text("not saved: \(message)\(query)"), "not saved: \(message) - while executing `[redacted]")
    }

    func testWhatTheContractsCasesDoNotHave() {
        let hidden = "fail\nDETAIL:  [redacted]"
        let far = String(repeating: "é", count: 98)
        let many = String(repeating: "a, ", count: 300)
        let set = String(repeating: "é", count: 299)
        let spaces = String(repeating: " ", count: 20)
        let cases = [
            // what may come after a line of Postgres
            ("fail\nDETAIL:  x\n[SQL: y]", hidden + "\n[SQL: y]"),
            ("fail\nDETAIL:  x\nCaused by: y", hidden + "\nCaused by: y"),
            ("fail\nDETAIL:  x\nPOSIÇÃO 12: y", hidden + "\nPOSIÇÃO 12: y"),
            ("fail\nDETAIL:  x\nHINTS y\nabc", hidden),
            ("fail\nLINE x: y", "fail\nLINE x: y"),
            // a statement and its values
            ("delete from t where a = 'it\\'s' - failed", "delete from t where a = '[redacted]' - failed"),
            ("update t set a = 'x' - failed", "update t set a = '[redacted]' - failed"),
            ("select 'x - failed", "select '[redacted] - failed"),
            ("updated 'x' - failed", "updated 'x' - failed"),
            // sentences with no end, or with no value
            ("Chave (ação)=(ana) já existe", "Chave (ação)=([redacted]) já existe"),
            ("Failing row contains (7, ana", "Failing row contains ([redacted]"),
            ("invalid input syntax for x: ana", "invalid input syntax for x: ana"),
            ("syntax error at or near \"", "syntax error at or near \""),
            ("Truncated incorrect ", "Truncated incorrect "),
            ("invalid input syntax for x", "invalid input syntax for x"),
            ("malformed record literal: \"(ana\"", "malformed record literal: \"[redacted]\""),
            ("Truncated incorrect value: 'ana' for column 'x'", "Truncated incorrect value: '[redacted]' for column 'x'"),
            (#"Chave (a)=(ana) existe\nb (c)"#, #"Chave (a)=([redacted]) existe\nb (c)"#),
            (#"E("x\nparams: ana")"#, #"E("x\nparams: [redacted]"#),
            // a statement up to the last dash, and a backslash that escapes nothing
            ("SELECT 'ana' - 'b c' - 'x y'", "SELECT '[redacted]' - '[redacted]' - 'x y'"),
            (#"select 'a\-b' - x"#, "select '[redacted]' - x"),
            ("select 'a'é' - x", "select '[redacted]' - x"),
            ("invalid URL escape \"a\", SQL: \"b@c\"", "invalid URL escape \"[redacted]\""),
            // a sentence with no sign that a value starts
            ("it started at position 7 in SQL select ana", "it started at position 7 in SQL [redacted]"),
            ("update   set x = 'ana' - z", "update   set x = '[redacted]' - z"),
            ("[HY000] [SELECT 'ana']", "[HY000] [SELECT '[redacted]']"),
            // where a repeated statement ends
            (#"[SQL: select 1]\n'x y'"#, #"[SQL: select [redacted]]\n'x y'"#),
            // a text that was cut in the value: the bracket may be of it
            ("SQL [select 'ana]; b…", "SQL [select '[redacted]"),
            // how far the `set` is, and the spaces before a statement
            (":\nupdate \(set)é set x='ana'", ":\nupdate \(set)é set x='[redacted]'"),
            (":\nupdate \(set)éé set x='ana'", ":\nupdate \(set)éé set x='ana'"),
            (":\nupdate a\nb set x='ana'", ":\nupdate a\nb set x='ana'"),
            (":\n\(spaces)select 'ana'", ":\n\(spaces)select '[redacted]'"),
            (":\n \(spaces)select 'ana'", ":\n \(spaces)select 'ana'"),
            // a password with spaces: on the same line, near, and with no quote before the `@`
            ("a://b:c d\ne@f", "a://b:c d\ne@f"),
            ("a://b:c 'd@e", "a://b:c 'd@e"),
            ("a://b:c \(far)@e", "a://b:[redacted]@e"),
            ("a://b:c é\(far)@e", "a://b:c é\(far)@e"),
            // the columns of a key, far from its value and on another line
            ("Key (\(many)b)=(ana) x", "Key (\(many)b)=([redacted]) x"),
            ("Key (a\nb)=(ana) x", "Key (a\nb)=(ana) x"),
            ("Key (a)=(ana) already exists.\nf(x)=(2)", "Key (a)=([redacted]) already exists.\nf(x)=(2)"),
            // a statement with no end
            ("[SQL: select 'ana'", "[SQL: select '[redacted]'"),
            // a text inside another
            (#"column \"ana@x\" does not exist"#, #"column \"[redacted]\" does not exist"#),
            (#"C:\nDETAIL:  ana\nHINT:  x"#, #"C:\nDETAIL:  [redacted]\nHINT:  x"#),
        ]
        for (text, expected) in cases {
            XCTAssertEqual(Redact().text(text), expected)
            XCTAssertEqual(Redact().text(expected), expected)
        }
        // a statement that starts in the value of another is not one
        XCTAssertEqual(Redact().text("[SQL: 'a]\n[SQL: b' 'c'"), "[SQL: '[redacted]' 'c'")
        // the search for fields would hide this one too, for its `token:`
        XCTAssertEqual(DriverText.hide("unrecognized token: \"'ana\""), "unrecognized token: \"[redacted]\"")
    }

    /// What the contract's texts do not cover: each of these would be read to its end thousands of times.
    func testTheSearchReadsTheTextOnce() {
        for (piece, count) in [
            ("a://b:c@", 4000), (" near '", 4500), ("Failing row contains (a) ", 1300), ("\nLINE 1: )=([redacted]", 1400),
            (#"\nDETAIL:  x"#, 2700), (")=(", 10000), ("\n (a)=()", 4000), ("column \"a", 3600), ("a://b:c ", 4000),
            (":\ncreate user a ", 2000), (" update a set b=", 2000), (":\nwith a", 3500), ("select $a", 3500), ("[SQL: 'a", 3500),
            ("` invocation", 2700),
        ] {
            let text = String(repeating: piece, count: count)
            let best = (0..<3).map { _ in
                let start = DispatchTime.now().uptimeNanoseconds
                _ = Redact().text(text)
                return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            }.min()
            XCTAssertLessThan(best ?? 0, 200, piece)
        }
    }

    /// Text with characters of more than one byte, cut anywhere: it neither breaks nor goes out in half.
    func testAnyPieceOfTheText() {
        let text = "é\nDETAIL:  Chave (é)=(à \"ç\") já existe.\nLÍNEA 1: 'ã' ftp://é:ü@ñ Failing row contains (é).\nPOSIÇÃO: 3"
        for start in text.indices {
            for end in text.indices[start...] {
                let piece = String(text[start..<end])
                let once = Redact().text(piece)
                XCTAssertFalse(once.contains("\u{FFFD}"), piece)
            }
        }
    }

    /// The spaces of the `\s` of JavaScript, which the contract is in, and what is not one there.
    func testASecretBesideASpaceOfAnyScript() {
        let wide = "\u{A0}\u{1680}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}".unicodeScalars.map { String($0) }
        let spaces = ["\t", "\u{0B}", "\u{0C}"] + wide + (0x2000...0x200A).compactMap(Unicode.Scalar.init).map { String($0) }
        for s in spaces {
            let cases: [(String, String)] = [
                ("x\(s)token=abc\(s)def", "x\(s)token=[redacted]\(s)def"),
                ("{password: \"s\(s)3\"}", "{password: \"[redacted]\"}"),
                ("{password:\(s)s3}", "{password:[redacted]}"),
                ("x\(s)Bearer abcdef123456\(s)y", "x\(s)Bearer [redacted]\(s)y"),
                ("a://b:c@d\(s)e", "a://b:[redacted]@d\(s)e"),
                ("a://b:c\(s)d@e", "a://b:[redacted]@e"),
                ("no at or near \"ana x\"\(s){\"token\":\"a\"}", "no at or near \"[redacted]\"\(s){\"token\":\"[redacted]\"}"),
                (":\nupdate\(s)a\(s)set\(s)b\(s)= 7", ":\nupdate\(s)a\(s)set\(s)b\(s)= [redacted]"),
                ("[x] [select\(s)'a']", "[x] [select\(s)'[redacted]']"),
                ("select 'a' - no\n\(s)at b - c", "select '[redacted]' - no\n\(s)at b - c"),
                ("AnyHashable(\"token\"):\(s)\"x\"\(s)token: \"a\"", "AnyHashable(\"token\"):\(s)\"[redacted]\"\(s)token: \"[redacted]\""),
                ("password: Optional(\"a\")\(s)token: \"b\"", "password: [redacted]\(s)token: \"[redacted]\""),
            ]
            for (text, expected) in cases { XCTAssertEqual(Redact().text(text), expected, text.debugDescription) }
        }
        // what is not a space there ends no value
        for c in ["\u{1C}", "\u{1F}", "\u{85}", "\u{200B}", "\u{2060}"] {
            XCTAssertEqual(Redact().text("token=abc\(c)def x"), "token=[redacted] x")
            XCTAssertEqual(Redact().text("token=[redacted]\(c)def x"), "token=[redacted] x")
        }
    }
}
