package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.lang.management.ManagementFactory;
import java.lang.management.ThreadMXBean;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

/** What a driver writes in a text never leaves the app, by any path ({@code contract/driver_text.json}). */
@SuppressWarnings("unchecked")
class DriverTextTest extends WithClient {
    // no option lets it through
    private static final Redact.Policy OPEN = new Redact.Policy(null, null, List.of("password"), false);

    private static final ThreadMXBean CLOCK = ManagementFactory.getThreadMXBean();

    private static final String ADDRESS = "connect failed: postgres://shop:test@db.example/shop";
    private static final String ROW = "Duplicate entry 'ana@example.com' for key 'users.email'";

    private static String clean(String text) {
        return Redact.redactText(text, OPEN);
    }

    @Test
    void contract() throws Exception {
        Map<String, Object> c = ContractTest.load("driver_text.json");
        List<Map<String, Object>> cases = new ArrayList<>(ContractTest.list(c, "passwords"));
        cases.addAll(ContractTest.list(c, "rows"));
        cases.addAll(ContractTest.list(c, "statements"));
        assertTrue(cases.size() >= 154);
        for (Map<String, Object> k : cases) {
            assertEquals(k.get("expected"), clean((String) k.get("input")), (String) k.get("name"));
            assertEquals(k.get("expected"), clean((String) k.get("expected")), "again: " + k.get("name"));
        }
    }

    /** A log as a step of the trail: hidden before it is joined in one line and cut. */
    @Test
    void steps() throws Exception {
        List<Map<String, Object>> cases = ContractTest.list(ContractTest.load("driver_text.json"), "steps");
        assertTrue(cases.size() >= 2);
        for (Map<String, Object> k : cases) {
            Trail trail = new Trail();
            trail.log("info", (String) k.get("input"));
            assertEquals(k.get("expected"), trail.values().get(0).get("message"), (String) k.get("name"));
        }
    }

    @Test
    void cost() throws Exception {
        Map<String, Object> c = ContractTest.load("driver_text.json");
        List<Map<String, Object>> cases = ContractTest.list(c, "cost");
        assertTrue(cases.size() >= 17);
        // the machine compiles the code on the way
        for (int i = 0; i < 3; i++) for (Map<String, Object> k : cases) clean(ContractTest.join(k.get("input")));
        for (Map<String, Object> k : cases) assertFast(ContractTest.join(k.get("input")), ContractTest.join(k.get("expected")), c, (String) k.get("name"));
        // each beginning over and over, with no end
        for (String piece : new String[] {
            "a://b:c@", "a://b:c@d@", "invalid input syntax for ", "invalid input syntax for : \\\\\"", " at or near \"", "Failing row contains ()x",
            "dup key: {", "[parameters: ", "\nLINE 1: x", "\n   ", "( /* ", "; SQL statement:\n", "Bad value for type ", "Truncated value: '", "Batch entry ", "\n  Detail: ", "update x ", "jdbc:x;", "Truncated value: ''", "Duplicate entry '", "near \"a", " at or near \"a", "column \"", ")=(",
            "\\nLINE 1: x", "[SQL: ''", "a://b:c d", "jdbc:oracle:a/",
            "SQL ['", "SQL [", "SQL ['a'b", "] [select '", "] [update x", "SQL ['a']; ", "SQL [[", "SQL [\"@", "SQL [\\\"@", "SQL [\"@\"]; ", " started at position ", " started at position  in SQL ", " and token 'a@", " input 'a@", "update a set b = c ", "[update a set b ", "[insert into a ", "[with a ", "[delete from a ", "[create user a ", "[merge into a ", "select 'a - ", " - near 'select ",
            "$a$ select 'a' - ", "\n at select a, - ", "` invocation{", " query, but found `", " query, but found 'a' ", "Failed to parse ", "could not execute [", "Failed query: $a", "executing SQL [] ['", " [from 'a",
        }) {
            assertFast(piece.repeat(32_000 / piece.length()), null, c, piece);
        }
    }

    /** The time of this thread, and not of what else the machine is doing. */
    private static void assertFast(String text, String want, Map<String, Object> c, String name) {
        long best = Long.MAX_VALUE;
        for (int i = 0; i < 3; i++) {
            long started = CLOCK.getCurrentThreadCpuTime();
            String got = clean(text);
            best = Math.min(best, CLOCK.getCurrentThreadCpuTime() - started);
            if (want != null) assertEquals(want, got, name);
        }
        assertTrue(best <= ((Number) c.get("cost_max_ms")).longValue() * 1_000_000, name + ": " + best / 1_000_000 + " ms");
    }

    @Test
    void theDriversOfTheJvm() {
        // as H2 and the Postgres driver write them
        assertEquals("Unique index or primary key violation: \"PUBLIC.I ON PUBLIC.U(EMAIL NULLS FIRST) VALUES ( /* [redacted])\"; SQL statement:\n[redacted] [23505-232]",
                clean("Unique index or primary key violation: \"PUBLIC.I ON PUBLIC.U(EMAIL NULLS FIRST) VALUES ( /* 1 */ 'ana@example.com' )\"; SQL statement:\ninsert into u values ('ana') [23505-232]"));
        assertEquals("Unique index or primary key violation: \"PRIMARY KEY ON PUBLIC.U(ID) ( /* [redacted])\"",
                clean("Unique index or primary key violation: \"PRIMARY KEY ON PUBLIC.U(ID) ( /* key:1 */ 1, 'ana@example.com', NULL)\""));
        assertEquals("Data conversion error converting \"[redacted]\" [22018-232]", clean("Data conversion error converting \"ana@example.com\" [22018-232]"));
        assertEquals("Cannot parse \"DATE\" constant \"[redacted]\"", clean("Cannot parse \"DATE\" constant \"2026-99-99\""));
        assertEquals("Numeric value out of range: \"[redacted]\"", clean("Numeric value out of range: \"99999999999\""));
        assertEquals("Value too long for column \"NAME CHARACTER VARYING(2)\": \"[redacted]\"", clean("Value too long for column \"NAME CHARACTER VARYING(2)\": \"'ana' (3)\""));
        assertEquals("Syntax error in SQL statement \"[redacted]\"; SQL statement:\n[redacted] [42000-232]",
                clean("Syntax error in SQL statement \"select \"a\"\nfrm 'ana'[*]\"; SQL statement:\nselect \"a\"\nfrm 'ana' [42000-232]"));
        assertEquals("Bad value for type int : [redacted]\n\tat x", clean("Bad value for type int : ana@example.com\n\tat x"));
        assertEquals("Bad value for type timestamp/date/time: [redacted]\n\tat x", clean("Bad value for type timestamp/date/time: ana@example.com\n\tat x"));
        assertEquals("Unterminated string literal started at position 7 in SQL [redacted]. Expected  char",
                clean("Unterminated string literal started at position 7 in SQL select 'ana\n. Expected  char"));
        assertEquals("Unterminated string literal started at position 7 in SQL [redacted]", clean("Unterminated string literal started at position 7 in SQL select 'ana"));
        assertEquals("ERROR: date/time field value out of range: \"[redacted]\"", clean("ERROR: date/time field value out of range: \"2026-99-99\""));
        assertEquals("ERROR: invalid value \"[redacted]\" for \"YYYY\"", clean("ERROR: invalid value \"ana\" for \"YYYY\""));
        assertEquals("Conversion failed when converting the nvarchar value '[redacted]' to data type int.",
                clean("Conversion failed when converting the nvarchar value 'ana@example.com' to data type int."));
        assertEquals("String or binary data would be truncated in table 'shop.dbo.users', column 'name'. Truncated value: '[redacted]'.",
                clean("String or binary data would be truncated in table 'shop.dbo.users', column 'name'. Truncated value: 'Ana'."));
        assertEquals("the value 'x' is fine", clean("the value 'x' is fine"));
    }

    /** What the cases of the contract do not say about where a value starts and ends. */
    @Test
    void theEndsOfTheValues() {
        for (String[] k : new String[][] {
            {"invalid value \\\"ana\\\" for \\\"YYYY\\\"",
                "invalid value \\\"[redacted]\\\" for \\\"YYYY\\\""},
            {"value \\\"99\\\" is out of range for type integer",
                "value \\\"[redacted]\\\" is out of range for type integer"},
            {"near \\\"'ana'\\\": syntax error",
                "near \\\"[redacted]\\\": syntax error"},
            {"(error at or near \"'ana'\") in \"x\"",
                "(error at or near \"[redacted]\") in \"x\""},
            {"the 'x' of [SQL: select 'ana']\nand 'y'",
                "the 'x' of [SQL: select '[redacted]']\nand 'y'"},
            {"the 'x' of [SQL: select 'ana']\\nand 'y'",
                "the 'x' of [SQL: select '[redacted]']\\nand 'y'"},
            {"open http://shop:x \"y z\" or write to ana@example.com",
                "open http://shop:x \"y z\" or write to ana@example.com"},
            {"malformed record literal: \"(ana\"", "malformed record literal: \"[redacted]\""},
            {"unrecognized token: \"'ana maria\"", "unrecognized token: \"[redacted]\""},
            {"E('Failed query\\nparams: ana')", "E('Failed query\\nparams: [redacted]"},
            {"Key (" + "a, ".repeat(200) + "b)=(ana)", "Key (" + "a, ".repeat(200) + "b)=([redacted])"},
            {"error at or near \"" + "a".repeat(301) + "\"", "error at or near \"[redacted]\""},
            {"error at or near \"" + "a".repeat(300) + "\"", "error at or near \"" + "a".repeat(300) + "\""},
            {"invalid input syntax for " + "a".repeat(299) + ": \"b\"", "invalid input syntax for " + "a".repeat(299) + ": \"b\""},
            {"http://shop:" + "a ".repeat(50) + "@db", "http://shop:[redacted]@db"},
            {"http://shop:" + "a ".repeat(50) + "b@db", "http://shop:" + "a ".repeat(50) + "b@db"},
        }) {
            assertEquals(k[1], clean(k[0]));
        }
        // which the rule of the names hides too
        assertEquals("unrecognized token: \"[redacted]\"", DriverText.clean("unrecognized token: \"'ana\"", false));
    }

    @Test
    void theLinesOfTheServer() {
        assertEquals("x\nLÍNEA 12: [redacted]\nHINT:  y", clean("x\nLÍNEA 12: 'ana'\nHINT:  y"));
        assertEquals("x\nDETAIL:  [redacted]\nCaused by: y", clean("x\nDETAIL:  ana\nand ana\n  ana\nCaused by: y"));
        assertEquals("x\nDETAIL:  [redacted]\n\t... 3 more", clean("x\nDETAIL:  ana\nABCDEFGHIJKLM: ana\nLINE ana: x\n\t... 3 more"));
        for (String own : new String[] {"x\nLINE : y", "x\nLINE 1234567890: y", "x\nLINEAR: y"}) assertEquals(own, clean(own));
    }

    /** Spring, jOOQ and Hibernate repeat the statement, and one put together by hand has the values in it. */
    @Test
    void theStatementsInBrackets() {
        for (String[] k : new String[][] {
            {"StatementCallback; SQL [select 'ana@example.com'::int]; ERROR: oops",
                "StatementCallback; SQL [select '[redacted]'::int]; ERROR: oops"},
            {"StatementCallback; bad SQL grammar [selec 'ana']", "StatementCallback; bad SQL grammar [selec '[redacted]']"},
            {"x; uncategorized SQLException for SQL [call f('a', 'it''s ]; b')]; SQL state [42]; it's 'c'",
                "x; uncategorized SQLException for SQL [call f('[redacted]', '[redacted]')]; SQL state [42]; it's 'c'"},
            {"SQL [select a[1], 'ana' from u]; can't, 'b'", "SQL [select a[[redacted]], '[redacted]' from u]; can't, 'b'"},
            {"SQL [select '' from u]", "SQL [select '' from u]"},
            // between double quotes there is a name, or the value of who mixed them up
            {"bad SQL grammar [select \"o\".\"full name\" from o where email = \"ana@example.com\" and n = 'it']",
                "bad SQL grammar [select \"o\".\"full name\" from o where email = \"[redacted]\" and n = '[redacted]']"},
            {"E('SQL [select \\\"id\\\", \\\"ana@example.com\\\", 'x']; \\\"y@z\\\"')", "E('SQL [select \\\"id\\\", \\\"[redacted]\\\", '[redacted]']; \\\"y@z\\\"')"},
            {"SQL [select \"O'Brien\", 'ana']; ERROR: oops", "SQL [select \"[redacted]\", '[redacted]']; ERROR: oops"},
            {"SQL [select \"ana@example.com]; ERROR: oops", "SQL [select \"[redacted]]; ERROR: oops"},
            // nobody escaped the value
            {"SQL [select 1 where n = 'O'Brien']; ERROR: oops", "SQL [select [redacted] where n = '[redacted]']; ERROR: oops"},
            {"SQL [select 1 where n = 'ana]; ERROR: oops [x]", "SQL [select [redacted] where n = '[redacted]]; ERROR: oops [x]"},
            {"bad SQL grammar [select 'ana]", "bad SQL grammar [select '[redacted]]"},
            {"SQL [select 'ana", "SQL [select '[redacted]"},
            // the text of MySQL has an apostrophe of its own
            {"JDBC exception executing SQL [Table 'shop.u' doesn't exist] [select 'ana' from u] [n/a]",
                "JDBC exception executing SQL [Table 'shop.u' doesn't exist] [select '[redacted]' from u] [n/a]"},
            {"could not execute statement [ERROR: x] [update u set name = 'ana']", "could not execute statement [ERROR: x] [update u set name = '[redacted]']"},
            {"[a] ['b'] and ['c']", "[a] ['b'] and ['c']"},
        }) {
            assertEquals(k[1], clean(k[0]));
            assertEquals(k[1], clean(k[1]), "again: " + k[1]);
        }
        for (String[] k : new String[][] {
            {"Failed query: select 'ana', 'x'\\nparams: 7", "Failed query: select '[redacted]', '[redacted]'\\nparams: [redacted]"},
            {"### SQL: select 'ana'\\n### Cause: can't", "### SQL: select '[redacted]'\\n### Cause: can't"},
            {"[SQL: select 'a']\n'b' [SQL: select 'c']\n'd'", "[SQL: select '[redacted]']\n'b' [SQL: select '[redacted]']\n'd'"},
            {"Bad value for type int : ana\\n\\tat x", "Bad value for type int : [redacted]\\n\\tat x"},
            {"x (SQL: select ana", "x (SQL: [redacted]"},
            {"SQL [select 'ana é' where n = 'O'\u00c9ric'] x", "SQL [select '[redacted]' where n = '[redacted]'] x"},
        }) {
            assertEquals(k[1], clean(k[0]));
        }
        // as Hibernate writes them
        for (String[] k : new String[][] {
            {"JDBC exception executing SQL [ERROR: syntax error at or near \"selec\"\n  Position: 1] [selec id from u where e = 'ana@example.com']",
                "JDBC exception executing SQL [ERROR: syntax error at or near \"selec\"\n  Position: 1] [selec id from u where e = '[redacted]']"},
            {"JDBC exception executing SQL [select 1 from u where e = 'ana@example.com'] [ERROR: column \"nope\" can't be 'it'] [n/a]",
                "JDBC exception executing SQL [select [redacted] from u where e = '[redacted]'] [ERROR: column \"nope\" can't be 'it'] [n/a]"},
            {"JDBC exception executing SQL [selec 1 where e = 'ana'] [ERROR: can't] [n/a]", "JDBC exception executing SQL [selec [redacted] where e = '[redacted]'] [ERROR: can't] [n/a]"},
            {"At 1:14 and token ''ana'', extraneous input ''ana'' expecting <EOF> [from Person p 'ana']",
                "At 1:14 and token '[redacted]', extraneous input '[redacted]' expecting <EOF> [from Person p '[redacted]']"},
            {"Column \"ana@example.com\" not found; SQL statement:\nselect 1 [42122-260]", "Column \"[redacted]\" not found; SQL statement:\n[redacted] [42122-260]"},
            {"At 1:30, token recognition error at: ''ana@example.com' [from Person p where p.email = 'ana@example.com]",
                "At 1:30, token recognition error at: '[redacted]' [from Person p where p.email = '[redacted]]"},
            {"as code \"oops; SQL statement:\\nselec 'ana' [42001-260]\"", "as code \"oops; SQL statement:\\n[redacted] [42001-260]\""},
            {"\"violation: \\\"U(E) VALUES ( /* 1 */ 'ana' )\\\"; x\"", "\"violation: \\\"U(E) VALUES ( /* [redacted])\\\"; x\""},
            {"Column \"P.NOPE\" not found", "Column \"P.NOPE\" not found"},
            {"Could not prepare statement [oops] [selec 'ana']", "Could not prepare statement [oops] [selec '[redacted]']"},
            {"Could not resolve attribute 'x' of 'Person' [from Person p where p.x = 'ana']",
                "Could not resolve attribute 'x' of 'Person' [from Person p where p.x = '[redacted]']"},
            {"oops [delete Person p where p.x = 'ana']", "oops [delete Person p where p.x = '[redacted]']"},
            {"At 1:33 and token 'whre', mismatched input 'whre', expecting one of: <EOF>, '+' [from Person p where p.x = 'ana' whre 7]",
                "At 1:33 and token 'whre', mismatched input 'whre', expecting one of: <EOF>, '+' [from Person p where p.x = '[redacted]' whre [redacted]]"},
            {"At 1:15 and token ''ana'', mismatched input ''ana'', expecting one of: <EOF> [from Person p 'ana']",
                "At 1:15 and token '[redacted]', mismatched input '[redacted]', expecting one of: <EOF> [from Person p '[redacted]']"},
            {"At 1:15 and token '<EOF>', no viable alternative at input 'p.x = *'ana'' [from Person p where p.x = 'ana']",
                "At 1:15 and token '<EOF>', no viable alternative at input '[redacted]' [from Person p where p.x = '[redacted]']"},
            {"Expecting a native mutation query, but found `select n from u where e = ?1 and a = 7`", "Expecting a native mutation query, but found `select n from u where e = ?1 and a = [redacted]`"},
            {"Expecting a mutation query, but found 'from Person where n = 'ana''\n\tat a.B.c(B.java:7)", "Expecting a mutation query, but found 'from Person where n = '[redacted]''\n\tat a.B.c(B.java:7)"},
            {"Expecting a selection query, but found `delete Person where n = 'ana", "Expecting a selection query, but found `delete Person where n = '[redacted]"},
            {"a query, but found 7 of 'ana'", "a query, but found 7 of 'ana'"},
            {"options [from] and ['x']", "options [from] and ['x']"},
            // what an app writes between brackets
            {"open [from Monday to 5], [Delete Account 5] or [the statement [x] [5 items]]", "open [from Monday to 5], [Delete Account 5] or [the statement [x] [5 items]]"},
        }) {
            assertEquals(k[1], clean(k[0]));
        }
        // a cut text may have lost the end of the value, and the bracket is of the value
        assertEquals("SQL [select '[redacted]", DriverText.clean("SQL [select 'ana]; ana", true));
    }

    @Test
    void theStatementsWithTheirValues() {
        assertEquals("Update users set name = '[redacted]' where id = '[redacted]' - oops", clean("Update users set name = 'D\\'Ana' where id = '7' - oops"));
        assertEquals(" delete  from users where name = '[redacted]' - oops 'x'", clean(" delete  from users where name = 'ana' - oops 'x'"));
        for (String own : new String[] {"update 'x' - done", "insert 'x' - done", "delete 'x' - done", "updated 'x' - done", "selected 'x' - done"}) {
            assertEquals(own, clean(own));
        }
    }

    /** What the rules of the parameters and the fields already hide, and an address has no user for. */
    @Test
    void theAddressesOfJdbc() {
        Redact.Policy usual = Redact.Policy.defaults();
        for (String[] k : new String[][] {
            {"jdbc:postgresql://db.example/shop?user=shop&password=test", "jdbc:postgresql://db.example/shop?user=shop&password=[redacted]"},
            {"jdbc:postgresql://db.example/shop?password=test&user=shop&ssl=true", "jdbc:postgresql://db.example/shop?password=[redacted]&user=shop&ssl=true"},
            {"jdbc:mysql://shop:test@db.example:3306/shop", "jdbc:mysql://shop:[redacted]@db.example:3306/shop"},
            {"No suitable driver found for jdbc:sqlserver://db.example:1433;databaseName=shop;user=shop;password=test;encrypt=true",
                "No suitable driver found for jdbc:sqlserver://db.example:1433;databaseName=shop;user=shop;password=[redacted]"},
            {"{url=jdbc:postgresql://db.example/shop?user=shop&password=test, user=shop, password=test}",
                "{url=jdbc:postgresql://db.example/shop?user=shop&password=[redacted], user=shop, password=[redacted]}"},
        }) {
            String got = Redact.redactText(k[0], usual);
            assertFalse(got.contains("test"), got);
            if (!k[0].startsWith("{")) assertEquals(k[1], got);
        }
    }

    /** Those with a shape of their own, that no option lets through. */
    @Test
    void theAddressesOnlyJdbcHas() {
        assertEquals("jdbc:sqlserver://db.example;user=shop;password=[redacted];encrypt=true", clean("jdbc:sqlserver://db.example;user=shop;password=test&#1;encrypt=true"));
        assertEquals("'jdbc:sqlserver://db.example;Password=[redacted];a=b;' refused", clean("'jdbc:sqlserver://db.example;Password={te;st 1};a=b;' refused"));
        assertEquals("jdbc:oracle:thin:shop/[redacted]@//db.example:1521/shop", clean("jdbc:oracle:thin:shop/test@//db.example:1521/shop"));
        for (String open : new String[] {"jdbc:oracle:thin:@//db.example/shop", "jdbc:h2:mem:shop;MODE=x", "jdbc:x;password=", "jdbc:oracle:thin:shop"}) {
            assertEquals(open, clean(open));
        }
    }

    @Test
    void noPathLetsItOut() throws Exception {
        Client c = start(options().redact(new RedactOptions().patterns(false).allow("password")));
        for (String text : new String[] {ADDRESS, ROW}) {
            c.withUser("u_1", null, () -> {
                c.log("info", text, null);
                // past the cut of the step, which would leave half a password
                c.log("info", "x".repeat(280) + " postgres://shop:test@db.example", null);
                c.log("info", "ERROR: bad\n  Detail: (ana@example.com)", null);
                c.log("info", "not saved", Map.of("reason", text, text, List.of(text)));
                c.log("error", "not saved", Map.of("error", new IllegalStateException(text, new RuntimeException(text))));
                c.captureError(new IllegalStateException("not saved: " + text, new RuntimeException(text)), Map.of("reason", text));
                c.track("failed", Map.of("reason", text));
                return null;
            });
        }
        assertTrue(c.flush(3000));
        assertEquals(2, ingest.errors().size());
        assertEquals(10, ingest.items("/v1/logs").size());
        for (FakeIngest.Received r : ingest.received) {
            assertFalse(r.body.contains("ana@example.com") || r.body.contains("shop:t"), r.body);
        }
        assertEquals("connect failed: postgres://shop:[redacted]@db.example/shop", ingest.items("/v1/logs").get(0).get("message"));
        // they go in parallel, and arrive in any order
        String events = ingest.errors().toString();
        assertTrue(events.contains("reason=Duplicate entry '[redacted]' for key 'users.email'"), events);
        assertTrue(events.contains("message=Duplicate entry '[redacted]' for key"), "the step too");
    }
}
