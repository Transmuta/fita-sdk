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
            (":\nupdate a\nb set x='ana'", ":\nupdate a\nb set x='[redacted]'"),
            (":\n\(spaces)select 'ana'", ":\n\(spaces)select '[redacted]'"),
            (":\n \(spaces)select 'ana'", ":\n \(spaces)select 'ana'"),
            // the words between the first one and the table, and what is almost a whole statement
            ("update ignore set name = 'ana'", "update ignore set name = '[redacted]'"),
            ("update or ignore or people set name = 'ana'", "update or ignore or people set name = '[redacted]'"),
            ("update low_priority ignore only people set name = 'ana'", "update low_priority ignore only people set name = '[redacted]'"),
            ("update or abort the job 7", "update or abort the job 7"),
            (
                "update people p left outer join shops s using (id) set p.name = 'ana'",
                "update people p left outer join shops s using (id) set p.name = '[redacted]'"
            ),
            (
                "update people p join shops s on s.id = p.id\nset p.name = 'ana'",
                "update people p join shops s on s.id = p.id\nset p.name = '[redacted]'"
            ),
            ("update people join the list 7", "update people join the list 7"),
            ("delete quick quick quick from only where name = 'ana'", "delete quick quick quick from only where name = '[redacted]'"),
            ("delete ignore people where name = 'ana'", "delete ignore people where name = 'ana'"),
            (
                "delete low_priority from only people using x where a = 'ana'",
                "delete low_priority from only people using x where a = '[redacted]'"
            ),
            ("replace delayed low_priority into people values ('ana')", "replace delayed low_priority into people values ('ana')"),
            ("replace delayed people ('ana')", "replace delayed people ('ana')"),
            (
                "insert into people as \"the_people\" (name) values ('ana')",
                "insert into people as \"the_people\" (name) values ('[redacted]')"
            ),
            ("insert into people as select 'ana'", "insert into people as select 'ana'"),
            ("insert into people as the list 7", "insert into people as the list 7"),
            (
                "merge into people p using ( values ('ana')) s on 1 = 1",
                "merge into people p using ( values ('[redacted]')) s on [redacted] = [redacted]"
            ),
            ("merge into people using (the list 7)", "merge into people using (the list 7)"),
            ("merge into people using shops for 'ana'", "merge into people using shops for 'ana'"),
            ("merge into people using shops s on 'ana'", "merge into people using shops s on 'ana'"),
            ("merge into people using shops s on\na = 'ana'", "merge into people using shops s on\na = 'ana'"),
            ("merge into people with 7", "merge into people with 7"),
            ("update ignore \\`people\\` set name = \"ana\"", "update ignore \\`people\\` set name = \"[redacted]\""),
            ("update `people` set name = \"ana\"", "update `people` set name = \"[redacted]\""),
            ("delete from only people - 'ana' - failed", "delete from only people - 'ana' - failed"),
            (
                "delete ignore from only people p where a = 'ana' - failed",
                "delete ignore from only people p where a = '[redacted]' - failed"
            ),
            ("replace low_priority into people set a = 'ana' - failed", "replace low_priority into people set a = '[redacted]' - failed"),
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
            XCTAssertLessThanOrEqual(Growth().ratio([(piece, count)]) { _ = Redact().text($0) }, Growth().maxRatio, piece)
        }
    }

    /// The measure sees a rule that is quadratic: each `ab` looks for an end that is not there.
    func testTheMeasureOfTheCost() {
        func ends(_ text: String, _ find: (Bytes, Int) -> Int?) {
            let bytes = Bytes(Array(text.utf8))
            var next = 0
            while let at = bytes.find(Array("ab".utf8), from: next) { next = max(at + 1, find(bytes, at) ?? 0) }
        }
        let text = [("ab", 4000)]
        XCTAssertGreaterThan(
            Growth().ratio([("ab", 12000)]) { ends($0) { $0.last(Array("z".utf8), from: $1, to: $0.count) } }, Growth().maxRatio)
        XCTAssertLessThanOrEqual(Growth().ratio(text) { ends($0) { _, _ in nil } }, Growth().maxRatio)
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

    /// An unusual space is part of a parameter's value: nobody knows which side of it the secret is on.
    func testASecretBesideASpaceOfAnyScript() {
        let wide = "\u{85}\u{A0}\u{1680}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}".unicodeScalars.map { String($0) }
        let spaces = ["\t", "\u{0B}", "\u{0C}"] + wide + (0x2000...0x200A).compactMap(Unicode.Scalar.init).map { String($0) }
        for s in spaces {
            var cases: [(String, String)] = [
                ("x\(s)token=abc\(s)def", "x\(s)token=[redacted]\(s == "\t" ? "\tdef" : "")"),
                ("{password: \"s\(s)3\"}", "{password: \"[redacted]\"}"),
                ("{password:\(s)s3}", "{password:\(s)[redacted]}"),
                ("{password\(s): s3}", "{password\(s): [redacted]}"),
                ("{a: 1,\(s)password: s3}", "{a: 1,\(s)password: [redacted]}"),
                ("x\(s)Bearer\(s)abcdef123456\(s)y", "x\(s)Bearer\(s)[redacted]\(s)y"),
                ("a://b:c@d\(s)e", "a://b:[redacted]@d\(s)e"),
                ("a://b:c\(s)d@e", "a://b:[redacted]@e"),
                ("AnyHashable(\"token\"):\(s)\"x\"\(s)token: \"a\"", "AnyHashable(\"token\"):\(s)\"[redacted]\"\(s)token: \"[redacted]\""),
                ("password: Optional(\"a\")\(s)token: \"b\"", "password: [redacted]\(s)token: \"[redacted]\""),
            ]
            // what no language's `\s` but a few has
            if s != "\u{85}" {
                cases += [
                    ("no at or near \"ana x\"\(s){\"token\":\"a\"}", "no at or near \"[redacted]\"\(s){\"token\":\"[redacted]\"}"),
                    (":\nupdate\(s)a\(s)set\(s)b\(s)= 7", ":\nupdate\(s)a\(s)set\(s)b\(s)= [redacted]"),
                    ("[x] [select\(s)'a']", "[x] [select\(s)'[redacted]']"),
                    ("select 'a' - no\n\(s)at b - c", "select '[redacted]' - no\n\(s)at b - c"),
                ]
            }
            for (text, expected) in cases { XCTAssertEqual(Redact().text(text), expected, text.debugDescription) }
        }
        // what is not a space there ends no value
        for c in ["\u{1C}", "\u{1F}", "\u{200B}", "\u{2060}"] {
            XCTAssertEqual(Redact().text("token=abc\(c)def x"), "token=[redacted] x")
            XCTAssertEqual(Redact().text("token=[redacted]\(c)def x"), "token=[redacted] x")
        }
    }

    /// The real texts of GRDB's trace and errors.
    func testGRDB() {
        for (text, clean) in [
            (
                "0.001s SELECT * FROM \"user\" WHERE (\"email\" = 'ana o''x \"y\" ] z\nbia, 5 } w') AND (\"age\" > 700123)",
                "0.001s SELECT * FROM \"user\" WHERE (\"email\" = '[redacted]') AND (\"age\" > [redacted])"
            ),
            (
                "0.000s INSERT INTO \"user\" (\"id\", \"email\") VALUES (NULL,'ana ] z')",
                "0.000s INSERT INTO \"user\" (\"id\", \"email\") VALUES (NULL,'[redacted]')"
            ),
            ("Key not found in table user: [email:\"zoe \\\"y\\\" ] z\\nbia\"]", "Key not found in table user: [[redacted]]"),
            (
                "could not decode Int from database value NULL - column: \"age\", column index: 2, row: [id:2 email:\"bia ] z\" age:NULL], sql: `SELECT * FROM \"user\"`, arguments: []",
                "could not decode Int from database value NULL - column: \"age\", column index: 2, row: [[redacted]]"
            ),
        ] {
            XCTAssertEqual(Redact().text(text), clean)
            XCTAssertEqual(Redact().text(clean), clean)
        }
        for text in [
            "0.250s with 3 retries", "0.120s update available: 1.4.2", "1.250s select a size and add 2", "0.001s SELECT * FROM \"user\"",
        ] {
            XCTAssertEqual(Redact().text(text), text)
        }
    }

    /// What an app logs is not a query, whatever its words are.
    func testWhatAnAppLogsStays() {
        for text in [
            "GET /orders/41 200 in 12ms", "(1.2ms) painted 3 of 5 cards", "[2026-12-28 10:00:00] opened the cart with 3 items",
            "-- 3 items --", "\u{1B}[32mready\u{1B}[0m in 41 ms", "select a size and add 2 to the cart", "update available: 1.4.2 -> 1.5.0",
            "Sent 3 messages with args [a, 1]", "sync took 41ms: {\"pages\": 3, \"items\": [1, 2]}", "failed to open 'cart.db' (3 tries)",
            "with 2 items from the cart, delete 1", "parameters: 3",
        ] {
            XCTAssertEqual(Redact().text(text), text)
            let log = JSON.object([("message", .string(text)), ("logger", .string("app.cart"))])
            XCTAssertEqual(Redact().cleanItem(type: "log", log)["message"]?.string, text)
        }
    }

    func testWhatComesFirstIsReadFirst() {
        for (text, clean) in [
            // the query is the value that the sentence repeats, and the sentence, the one of the query
            (
                "invalid input syntax for type integer: \"Query: select 'ana\" x",
                "invalid input syntax for type integer: \"[redacted]"
            ),
            (
                "Query: select a from t where b = 'near \"x' and c = 7",
                "Query: select a from t where b = '[redacted]"
            ),
            (
                "failingDocumentId: 7, Query: select a from t where b = 'ana'",
                "failingDocumentId: [redacted], Query: select a from t where b = '[redacted]'"
            ),
            (
                "'ana' does not appear to be an IPv4 or IPv6 network\nQuery: select 'bia'",
                "'[redacted]' does not appear to be an IPv4 or IPv6 network\nQuery: select '[redacted]'"
            ),
            // the number of a line of Postgres is hidden with the statement before it
            (
                "with x as (select 1) syntax error at end of input\nLINE 1: SELECT ana",
                "with x as (select [redacted]) syntax error at end of input\nLINE [redacted]: [redacted]"
            ),
            // Hibernate, new and old, and EF Core, which may hide its values itself
            (
                "Slow query took 12 milliseconds [select a from t where b = 'ana']",
                "Slow query took 12 milliseconds [select a from t where b = '[redacted]']"
            ),
            (
                "SlowQuery: 12 milliseconds. SQL: 'select a from t where b = 7'",
                "SlowQuery: 12 milliseconds. SQL: 'select a from t where b = [redacted]'"
            ),
            (
                "[Parameters=[@a='?' (Size = 4) (DbType = String), @b='?']",
                "[Parameters=[@a='?' (Size = 4) (DbType = String), @b='?']"
            ),
            (
                "[Parameters=[@a='?' (DbType, @b='ana'",
                "[Parameters=[[redacted]"
            ),
            (
                "[Parameters=[@a='x], CommandType='y'], CommandType='Text'",
                "[Parameters=[[redacted]], CommandType='Text'"
            ),
            // a list with no quotes, after its name and a query with marks
            (
                "Query: select a from t where b = ? args: [ana, 41]",
                "Query: select a from t where b = ? args: [[redacted]]"
            ),
            (
                "Query: select a from t where b = :b bindArgs => [ana]",
                "Query: select a from t where b = :b bindArgs => [[redacted]]"
            ),
            (
                "Query: select xargs [ana] from t where b = c",
                "Query: select xargs [ana] from t where b = c"
            ),
            // an object: each query on its own, and the parameters alone are not one
            (
                "{\"sql\": \"select 'ana\", \"params\": [\"bia\"], \"n\": 'x'}",
                "{\"sql\": \"select '[redacted]\", \"params\": [[redacted]], \"n\": 'x'}"
            ),
            (
                "{\"params\": [\"bia\"], \"n\": 1}",
                "{\"params\": [\"bia\"], \"n\": 1}"
            ),
            (
                "select a from t x, (values ('ana', 7)) b",
                "select a from t x, (values ('[redacted]', [redacted])) b"
            ),
        ] {
            XCTAssertEqual(Redact().text(text), clean)
            XCTAssertEqual(Redact().text(clean), clean)
        }
    }

    /// In a statement, a group of digits in the middle of a token is a number: hidden alone, the rest would go out.
    func testATokenInAStatement() {
        let jwt = "eyJhbGci-4932-OiJI.eyJzdWIi-4932-OiJ1.c2ln-4932-bmF0"
        for (secret, hidden) in [("Bearer 8Sabcd-4932-joRpTi", "Bearer [redacted]"), (jwt, "[redacted]")] {
            for (text, clean) in [
                ("select * from t where a = \(secret) and b = 1", "select * from t where a = \(hidden) and b = [redacted]"),
                ("insert into t (a) values (\(secret)) - failed", "insert into t (a) values (\(hidden)) - failed"),
            ] {
                for known in [Known(), Known(query: true)] { XCTAssertEqual(Redact().text(text, known), clean) }
            }
            let log = JSON.object([
                ("rows", .int(0)), ("sql", .string("select ?")), ("where", .string("a = \(secret) and b = 1")),
            ])
            let query = Redact().cleanItem(type: "log", log)["where"]?.string
            XCTAssertEqual(query?.hasPrefix("a = \(hidden) and"), true)
        }
        XCTAssertEqual(Redact().text("updaet \(jwt) set a = 1", Known(query: true)), "updaet [redacted] set a = [redacted]")
    }

    func testASecretByItsNameInAStatement() {
        for (text, clean) in [
            ("select * from t where api_key=\"8S-4932-joRp\" and b = 1", "select * from t where api_key=\"[redacted]\" and b = [redacted]"),
            ("select * from t where password={8S-4932-joRp} and b = 1", "select * from t where password=[redacted] and b = [redacted]"),
            (
                "select * from t where token=1.5 and secret = 7 and b = 1",
                "select * from t where token=[redacted] and secret = [redacted] and b = [redacted]"
            ),
            ("select * from t where token=ana7 and b = 1", "select * from t where token=[redacted] and b = [redacted]"),
            ("select * from t where token = coração-9 and b = 1", "select * from t where token = [redacted] and b = [redacted]"),
            ("select * from t where secret = /9 and b = 1", "select * from t where secret = [redacted] and b = [redacted]"),
            ("select * from t where token = abc and b = 1", "select * from t where token = abc and b = [redacted]"),
            (
                "select * from t where token = nextval7(1) and b = 1",
                "select * from t where token = nextval7([redacted]) and b = [redacted]"
            ),
            ("select * from t where max_tokens = 9-1 and b = 1", "select * from t where max_tokens = [redacted] and b = [redacted]"),
            ("token: 8S-4932-joRpab7x and more", "token: [redacted] and more"),
            ("token: 8S-4932-joRpab7x(1)", "token: 8S-4932-joRpab7x(1)"),
            ("token: 1234567890123456", "token: 1234567890123456"),
            ("token := 8S-4932-joRpab7x", "token := 8S-4932-joRpab7x"),
            ("token => 8S-4932-joRpab7x", "token => 8S-4932-joRpab7x"),
            ("\"token\": 8S-4932-joRp", "\"token\": [redacted]"),
            ("secret:\n8S-4932-joRpab7x", "secret:\n8S-4932-joRpab7x"),
            ("Bearer \\u001b[32m8S-4932-joRp", "Bearer \\u001b[32m[redacted]"),
            ("\\e[0mBearer 8S-4932-joRp", "\\e[0mBearer [redacted]"),
            ("\u{1B}[xmBearer 8S-4932-joRp", "\u{1B}[xmBearer 8S-4932-joRp"),
            ("Bearer \u{1B}[1;2 8S-4932-joRp", "Bearer \u{1B}[1;2 8S-4932-joRp"),
        ] { XCTAssertEqual(Redact().text(text), clean) }
        let text = "select a from t where pin = 8S-4932-joRp"
        XCTAssertEqual(Redact(FitaRedact(fields: ["pin"])).text(text), "select a from t where pin = [redacted]")
    }

    func testTheShapesOfAStatement() {
        for (text, clean) in [
            (
                "update t set b plan set a = 7 - failed",
                "update t set b plan set a = [redacted] - failed"
            ),
            (
                "create user a identified by 'ana' - failed",
                "create user a identified by '[redacted]' - failed"
            ),
            (
                "create user a with a long name password 'ana' - failed",
                "create user a with a long name password '[redacted]' - failed"
            ),
            (
                "with x (a, b) as (select 7) select a from x - failed",
                "with x (a, b) as (select [redacted]) select a from x - failed"
            ),
            (
                "with x as not materialized (select 'ana') select a from x - failed",
                "with x as not materialized (select '[redacted]') select a from x - failed"
            ),
            (
                "with x as materialized (select 'ana') select a from x - failed",
                "with x as materialized (select '[redacted]') select a from x - failed"
            ),
            (
                "do json_x('ana') - failed",
                "do json_x('[redacted]') - failed"
            ),
            (
                "call shop.charge('ana', 41) - failed",
                "call shop.charge('[redacted]', [redacted]) - failed"
            ),
            (
                "call me (maybe) - failed",
                "call me (maybe) - failed"
            ),
            (
                "do sleep('ana') - failed",
                "do sleep('[redacted]') - failed"
            ),
            (
                "select a from t limit 7 - failed",
                "select a from t limit [redacted] - failed"
            ),
            (
                "select a from t order by a limit 7 offset 5 - failed",
                "select a from t order by a limit [redacted] offset [redacted] - failed"
            ),
            (
                "select a from t left join u on a = 7 - failed",
                "select a from t left join u on a = [redacted] - failed"
            ),
            (
                "select a from t natural left outer join u where a = 'ana' - failed",
                "select a from t natural left outer join u where a = '[redacted]' - failed"
            ),
            (
                "select a from t where a is not null and b = 'ana' - failed",
                "select a from t where a is not null and b = '[redacted]' - failed"
            ),
            (
                "select a from t where b not in ('ana') - failed",
                "select a from t where b not in ('[redacted]') - failed"
            ),
            (
                "select (select 'ana') - failed",
                "select (select '[redacted]') - failed"
            ),
            (
                "delete from t where a not like 'ana' - failed",
                "delete from t where a not like '[redacted]' - failed"
            ),
            (
                "/* web */ select a from t where b = 'ana' /* x",
                "/* web */ select a from t where b = '[redacted]' /* x"
            ),
            (
                "ER_DUP_ENTRY [SQL: select \"ana\"]",
                "ER_DUP_ENTRY [SQL: select \"[redacted]\"]"
            ),
            (
                "ORA-00001: x [SQL: select \"ana\"]",
                "ORA-00001: x [SQL: select \"ana\"]"
            ),
            (
                "ER_x [SQL: select \"ana\"]",
                "ER_x [SQL: select \"ana\"]"
            ),
            (
                "{ __knexQueryUid: 'aB', sql: `select a from t where b = 'ana'` }",
                "{ __knexQueryUid: 'aB', sql: `select a from t where b = '[redacted]'` }"
            ),
            (
                "{\\\"__knexQueryUid\\\":\\\"aB\\\",\\\"sql\\\":\\\"select a from t where b = 'ana'\\\"}",
                "{\\\"__knexQueryUid\\\":\\\"aB\\\",\\\"sql\\\":\\\"select a from t where b = '[redacted]'\\\"}"
            ),
            (
                "select a[1:3] from t where b = 'ana' - failed",
                "select a[[redacted]:[redacted]] from t where b = '[redacted]' - failed"
            ),
            (
                "select $tag$ana$tag$ - failed",
                "select [redacted] - failed"
            ),
            (
                "select $a from t where b = 'ana' - failed",
                "select $a from t where b = '[redacted]' - failed"
            ),
            (
                "select 'x', $1 - failed",
                "select '[redacted]', $1 - failed"
            ),
            (
                "mysql {\"sql\":\"select \\\"a\\\\\\\"na\\\" x from t\"}",
                "mysql {\"sql\":\"select \\\"[redacted]\\\" x from t\"}"
            ),
            (
                "select a from t \\nwhere b = 'ana'\\n - failed",
                "select a from t \\nwhere b = '[redacted]'\\n - failed"
            ),
            (
                "\\u001b[1mselect a from t where b = 'ana'\\u001b[0m",
                "select a from t where b = '[redacted]'"
            ),
            (
                "Query: select a from t where b = ? args: [ana, [redacted], 41]",
                "Query: select a from t where b = ? args: [[redacted]]"
            ),
            (
                "x b'ana' does not appear to be an IPv4 or IPv6 network",
                "x b'[redacted]' does not appear to be an IPv4 or IPv6 network"
            ),
            (
                "xb'ana' does not appear to be an IPv4 or IPv6 network",
                "xb'ana' does not appear to be an IPv4 or IPv6 network"
            ),
            (
                "select a from t where b = 'near \"x' and near \"y\": syntax error - near \"b\": syntax error",
                "select a from t where b = '[redacted]"
            ),
        ] {
            XCTAssertEqual(Redact().text(text), clean)
        }
    }

    func testTheNameOfALoggerNeverHidesLess() {
        for (text, clean) in [
            ("[db] select * from t where a = 'ana'", "[[redacted]] select * from t where a = '[redacted]'"),
            ("[2026-12-28 10:00:00] insert into t (a) values ('ana')", "[[redacted]] insert into t (a) values ('[redacted]')"),
            ("[1] Query: select * from t where a in ('ana')", "[1] Query: select * from t where a in ('[redacted]')"),
            ("('ana', 41)", "([redacted])"),
            ("Row ('ana', 41)", "Row ([redacted])"),
        ] {
            XCTAssertEqual(Redact().text(text, Known(query: true)), clean)
            XCTAssertEqual(Redact().text(clean, Known(query: true)), clean)
        }
        // GORM's structured logger, which writes the values between double quotes
        let trace = JSON.object([
            ("duration", .string("0.1ms")), ("rows", .int(0)), ("sql", .string("select * from p where a = \"ana\"")),
        ])
        for logger in ["gorm", "app"] {
            let log = JSON.object([("logger", .string(logger)), ("trace", trace)])
            let sql = Redact().cleanItem(type: "log", log)["trace"]?["sql"]?.string
            XCTAssertEqual(sql, "select * from p where a = \"[redacted]\"")
        }
    }
}
