package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.function.Consumer;
import java.util.stream.Collectors;
import org.junit.jupiter.api.Test;

/** What a driver writes in a text never leaves the app, by any path ({@code contract/driver_text.json}). */
@SuppressWarnings("unchecked")
class DriverTextTest extends WithClient {
    // no option lets it through
    private static final Redact.Policy OPEN = new Redact.Policy(null, null, List.of("password"), false);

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
        cases.addAll(ContractTest.list(c, "query_logs"));
        assertTrue(cases.size() >= 237);
        for (Map<String, Object> k : cases) {
            DriverText.Known known = new DriverText.Known(false, QueryLog.isLogger(k.get("logger")));
            assertEquals(k.get("expected"), Redact.redactText((String) k.get("input"), OPEN, known), (String) k.get("name"));
            assertEquals(k.get("expected"), Redact.redactText((String) k.get("expected"), OPEN, known), "again: " + k.get("name"));
        }
    }

    @Test
    void theLoggersOfTheQueries() throws Exception {
        List<String> names = (List<String>) ContractTest.load("driver_text.json").get("query_loggers");
        assertEquals(names.stream().map(name -> name.toLowerCase(Locale.ROOT)).collect(Collectors.toList()), QueryLog.LOGGERS);
        for (String name : names) {
            for (String logger : new String[] {name, name + ".x", name + ":x", name.toUpperCase(Locale.ROOT)}) assertTrue(QueryLog.isLogger(logger), logger);
            for (String logger : new String[] {name + "x", "x." + name}) assertFalse(QueryLog.isLogger(logger), logger);
        }
        assertFalse(QueryLog.isLogger(null));
    }

    /** A whole item, whose fields say more than the text. */
    @Test
    void items() throws Exception {
        List<Map<String, Object>> cases = ContractTest.list(ContractTest.load("driver_text.json"), "items");
        assertTrue(cases.size() >= 11);
        for (Map<String, Object> k : cases) {
            assertEquals(k.get("expected"), Redact.redactItem(k.get("type"), (Map<String, Object>) k.get("input"), Redact.Policy.defaults()), (String) k.get("name"));
        }
    }

    /** Knowing the logger never hides less: no word stays only because of it. */
    @Test
    void theLoggerNeverHidesLess() throws Exception {
        Map<String, Object> c = ContractTest.load("driver_text.json");
        for (String list : new String[] {"passwords", "rows", "statements", "query_logs", "steps"}) {
            for (Map<String, Object> k : ContractTest.list(c, list)) {
                String text = (String) k.get("input");
                String without = Redact.redactText(text, OPEN, DriverText.Known.NOTHING);
                assertNothingMore(without, Redact.redactText(text, OPEN, new DriverText.Known(false, true)), (String) k.get("name"));
            }
        }
        for (Map<String, Object> k : ContractTest.list(c, "items")) {
            Map<String, Object> item = new LinkedHashMap<>((Map<String, Object>) k.get("input"));
            item.remove("logger");
            String without = String.valueOf(Redact.redactItem("log", item, OPEN));
            for (String logger : QueryLog.LOGGERS) {
                item.put("logger", logger);
                Map<String, Object> with = new LinkedHashMap<>(Redact.redactItem("log", item, OPEN));
                with.remove("logger");
                assertNothingMore(without, with.toString(), logger + ": " + k.get("name"));
            }
        }
    }

    private static void assertNothingMore(String without, String with, String name) {
        List<String> more = words(with);
        for (String word : words(without)) more.remove(word);
        more.removeIf(word -> word.isEmpty() || word.equals("redacted"));
        assertEquals(List.of(), more, name + "\n" + with + "\n" + without);
    }

    private static List<String> words(String text) {
        return new ArrayList<>(List.of(text.split("[^\\p{L}\\p{N}@.]+")));
    }

    /** A log as a step of the trail: hidden before it is joined in one line and cut. */
    @Test
    void steps() throws Exception {
        List<Map<String, Object>> cases = ContractTest.list(ContractTest.load("driver_text.json"), "steps");
        assertTrue(cases.size() >= 2);
        for (Map<String, Object> k : cases) {
            Trail trail = new Trail();
            trail.log("info", (String) k.get("input"), (String) k.get("logger"), OPEN);
            assertEquals(k.get("expected"), trail.values().get(0).get("message"), (String) k.get("name"));
        }
    }

    /** A statement takes its numbers out, and never one of the middle of a token, which would let the rest go. */
    @Test
    void tokensInAStatement() {
        for (String token : new String[] {"Bearer 8S-4932-joRpTiLi", "eyJhbGciOi-7-J9.eyJzdWIi-4932-OiJ1.c2ln-41-bmF0"}) {
            String left = token.startsWith("Bearer") ? "Bearer [redacted]" : "[redacted]";
            for (String text : new String[] {
                "select * from t where a = %s and b = 1", "updaet %s set a = 1", "Failing row contains (7, %s).",
                "insert into t values (%s, 7) - duplicate entry", "(raised as a result of Query-invoked: select * from t where a = %s)",
            }) {
                String written = text.replace("%s", token);
                for (boolean query : new boolean[] {false, true}) {
                    DriverText.Known known = new DriverText.Known(false, query);
                    assertNoToken(Redact.redactText(written, OPEN, known));
                }
                Trail trail = new Trail();
                trail.log("info", written, "sequelize", OPEN);
                assertNoToken(trail.values().toString());
                assertNoToken(Errors.message(new IllegalStateException(written)));
            }
            Map<String, Object> item = Map.of("message", "x", "logger", "sequelize", "query", "select 1", "where", "a = " + token + " and b = 1");
            Map<String, Object> clean = Redact.redactItem("log", item, OPEN);
            assertEquals("a = " + left + " and b = [redacted]", clean.get("where"));
        }
    }

    /** The same for what a secret name has, and the names the app added are known too, also in an error's message. */
    @Test
    void secretsByNameInAStatement() {
        Redact.Policy policy = new Redact.Policy(List.of("voucher"), null, null, false);
        Redact.Policy before = Errors.policy;
        Errors.policy = policy;
        try {
            for (String field : new String[] {"token=%s", "token = %s", "api_key: %s", "{token:%s, b:1}", "{'token': '%s'}", "password=\"%s\"", "voucher = %s", "[token] => %s"}) {
                String written = "updaet t set a = 7 where b in (3) and " + field.replace("%s", "8S-4932-joRpTiLi");
                for (boolean query : new boolean[] {false, true}) assertNoToken(Redact.redactText(written, policy, new DriverText.Known(false, query)));
                assertNoToken(Redact.redactText(Errors.message(new IllegalStateException("insert into t values (7) - " + written)), policy));
                Trail trail = new Trail();
                trail.log("info", written, "sequelize", policy);
                assertNoToken(trail.values().toString());
            }
            assertNoToken(Redact.redactText("syntax error at or near \"{\"token\":[\"joRp','8S-4932']}\"", policy));
        } finally {
            Errors.policy = before;
        }
    }

    private static void assertNoToken(String text) {
        for (String piece : new String[] {"8S", "joRp", "eyJ", "OiJ1", "c2ln", "bmF0"}) assertFalse(text.contains(piece), text);
    }

    @Test
    void aLongStep() {
        Trail trail = new Trail();
        trail.log("info", "Failing row contains (" + "ana, ".repeat(500) + "7).", null, OPEN);
        assertEquals("Failing row contains ([redacted]).", trail.values().get(0).get("message"));
    }

    @Test
    void cost() throws Exception {
        Map<String, Object> c = ContractTest.load("driver_text.json");
        Growth growth = new Growth(c);
        List<Map<String, Object>> cases = ContractTest.list(c, "cost");
        assertTrue(cases.size() >= 27);
        for (Map<String, Object> k : cases) {
            DriverText.Known known = new DriverText.Known(false, QueryLog.isLogger(k.get("logger")));
            String name = (String) k.get("name");
            assertEquals(Growth.join(k.get("expected")), Redact.redactText(Growth.join(k.get("input")), OPEN, known), name);
            growth.check(name, k.get("input"), text -> Redact.redactText(text, OPEN, known));
        }
        // each beginning over and over, with no end
        for (String piece : new String[] {
            "a://b:c@", "a://b:c@d@", "invalid input syntax for ", "invalid input syntax for : \\\\\"", " at or near \"", "Failing row contains ()x",
            "dup key: {", "[parameters: ", "\nLINE 1: x", "\n   ", "( /* ", "; SQL statement:\n", "Bad value for type ", "Truncated value: '", "Batch entry ", "\n  Detail: ", "update x ", "jdbc:x;", "Truncated value: ''", "Duplicate entry '", "near \"a", " at or near \"a", "column \"", ")=(",
            "\\nLINE 1: x", "[SQL: ''", "a://b:c d", "jdbc:oracle:a/",
            "SQL ['", "SQL [", "SQL ['a'b", "] [select '", "] [update x", "SQL ['a']; ", "SQL [[", "SQL [\"@", "SQL [\\\"@", "SQL [\"@\"]; ", " started at position ", " started at position  in SQL ", " and token 'a@", " input 'a@", "update a set b = c ", "[update a set b ", "[insert into a ", "[with a ", "[delete from a ", "[create user a ", "[merge into a ", "select 'a - ", " - near 'select ",
            "$a$ select 'a' - ", "\n at select a, - ", "` invocation{", " query, but found `", " query, but found 'a' ", "Failed to parse ", "could not execute [", "Failed query: $a", "executing SQL [] ['", " [from 'a",
            "Token \"", "Expected JSON value, but found \"", "error processing query: Tree: ", "failingDocumentId: {", "consideredValue: \"", "bindings: [", "bindings: []__knexQueryUid", "binding parameter - [",
            "[Parameters=[", "near \"'", "select 'a': pq: ", ": ERROR: near 'select ", "do cast(", "Query: ", "Hibernate: select ", "(0.001) select a; args=(", "(0.001) select a; alias=", "Executing (default): select 'a'; ",
            "Execut", "(1ms) ", "(1ms) select ", "(1ms) /* ", "QUERY OK db=1 ", "[1ms] [rows:1] [", "[1ms] [rows:1] a {'", "[generated in 1s] (", "\nselect a from b ", "\nselect a from b where ", "\nupdate a set ", "\nwith a as (", "select a from b where c = 1 - ", "__knexQueryUid: 'a', ",
            "Setting SQL statement parameter value: , parameter value [", "The following parameters are used for x with: [", "Binding variable 1: ", "Named parameters: {", "Processing attribute `a` : value = ", "[QUOTED_STRING] x: '",
            "processQuery() : ", "HQL: from ", "SQL: 'prep0: ", "statement [prep0: select ", "generating (from ", "from a where b = 'c', time: 1ms, rows: 1", "==> Parameters: ", "                    : |", "a.", "a.b{",
            "[1ms] [rows:1] [ \"", "\u001b[1m query ",
            "{\"sql\": \"select ", "{\"sql\":\"", "{\"sql\":\"select a\",\"binds\":[", "unable to encode ", "unable to encode a into text format for ", "'a' does not appear to be an IPv4 or IPv6 ", "b'", "SlowQuery: 1 milliseconds. SQL: 'select ", "while executing `", "no such table: a\n", "\": syntax error\n", "select a from `b` where c = \"", "[a] ", "select ?1 args: [",
            "; update a set b = 'c'", "'insert into a (b) values (1)' ", "\"insert into a (b) values ('c') ", "\\\"select a from b where c = 1\\\", ", " - merge into a using b on c = d ", "caused by: insert into a as b values ('c",
        }) {
            for (DriverText.Known known : new DriverText.Known[] {DriverText.Known.NOTHING, new DriverText.Known(true, true), new DriverText.Known(false, true, true)}) {
                growth.check(piece, text -> Redact.redactText(text, OPEN, known));
            }
        }
    }

    /** What measures the cost sees a rule that is quadratic. */
    @Test
    void theMeasureOfTheCost() throws Exception {
        Growth growth = new Growth(ContractTest.load("driver_text.json"));
        Consumer<String> quadratic = text -> {
            int found = 0;
            for (int i = text.indexOf("ab"); i >= 0; i = text.indexOf("ab", i + 1)) if (text.indexOf("no end", i) >= 0) found++;
            assertEquals(0, found);
        };
        assertThrows(AssertionError.class, () -> growth.check("ab", quadratic));
        growth.check("ab", text -> assertEquals(-1, text.indexOf("no end")));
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
        assertEquals("unrecognized token: \"[redacted]\"", DriverText.clean("unrecognized token: \"'ana\"", false, DriverText.Known.NOTHING));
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
        assertEquals("SQL [select '[redacted]", DriverText.clean("SQL [select 'ana]; ana", true, DriverText.Known.NOTHING));
    }

    /** The logs of the libraries of the JVM, as each one wrote them, with the logger of the app's mapper in MyBatis's. */
    @Test
    void theLogsOfTheJvm() {
        for (String[] k : new String[][] {
            {"==>  Preparing: select * from users where email = 'ana@example.com' and id = ?", "==>  Preparing: select * from users where email = '[redacted]' and id = ?"},
            {"==> Parameters: 7(Integer), ana@example.com(String)", "==> Parameters: [redacted]"},
            {"<==        Row: 7, ana@example.com, 41", "<==        Row: [redacted]"},
            {"                         : |   9|ana@example.com|41|", "                         : |[redacted]|"},
            {"Binding variable 2       : ana (b) (varchar /* java.lang.String */)", "Binding variable 2       : [redacted] (varchar /* java.lang.String */)"},
            {"-> with bind values      : insert into users values (9, 'ana')", "-> with bind values      : insert into users values ([redacted], '[redacted]')"},
            {"Setting SQL statement parameter value: column index 2, parameter value [ana] b], value class [java.lang.String], SQL type unknown",
                "Setting SQL statement parameter value: column index 2, parameter value [[redacted]], value class [java.lang.String], SQL type unknown"},
            {"The following parameters are used for insert INSERT INTO users (id, email) VALUES(?, ?) with: [2, ana@example.com]",
                "The following parameters are used for insert INSERT INTO users (id, email) VALUES(?, ?) with: [[redacted]]"},
            {"Executing SQL query [select id from users where email = 'ana']", "Executing SQL query [select id from users where email = '[redacted]']"},
            {"SlowQuery: 3 milliseconds. SQL: 'prep8: select id from users where email = 'ana' group by id'", "SlowQuery: 3 milliseconds. SQL: 'prep8: select id from users where email = '[redacted]' group by id'"},
            {"HHH10002503: Releasing statement [prep0: select id from users where email = 'ana']", "HHH10002503: Releasing statement [prep0: select id from users where email = '[redacted]']"},
            {"HHH000117: HQL: from Person p where p.email = 'ana', time: 25ms, rows: 1", "HHH000117: HQL: from Person p where p.email = '[redacted]', time: 25ms, rows: 1"},
            {"Find: from Person p where p.email = 'ana'", "Find: from Person p where p.email = '[redacted]'"},
            {"Unable to locate HQL query plan in cache; generating (from Person p where p.email = 'ana')", "Unable to locate HQL query plan in cache; generating (from Person p where p.email = '[redacted]')"},
            {"QueryPlan#resolveHqlInterpretation( `from Person p where p.email = 'ana'` )", "QueryPlan#resolveHqlInterpretation( `from Person p where p.email = '[redacted]'` )"},
            {"Named parameters: {e=ana} b}", "Named parameters: {[redacted]}"},
            {"Processing attribute `email` : value = ana\nb", "Processing attribute `email` : value = [redacted]"},
        }) {
            assertEquals(k[1], clean(k[0]));
            assertEquals(k[1], clean(k[1]));
        }
        // the entity has no word of its own, and only the logger says what it is
        String entity = "com.shop.User{address=component[street]{street=Rua A}, email=ana@example.com}";
        assertEquals(entity, clean(entity));
        for (String logger : new String[] {"org.hibernate.internal.util.EntityPrinter", "org.hibernate.orm.core"}) {
            assertEquals("com.shop.User{[redacted]}", Redact.redactItem("log", Map.of("logger", logger, "message", entity), OPEN).get("message"));
            Trail trail = new Trail();
            trail.log("info", entity, logger, OPEN);
            assertEquals("com.shop.User{[redacted]}", trail.values().get(0).get("message"));
        }
    }

    /** Ordinary logs, and what only looks like the log of a query. */
    @Test
    void theLogsThatStay() {
        for (String text : new String[] {
            "(0.001) ]select 'ana'", "Query: [updates] 5 rows, 'gold'", "Hibernate: ]update the 'docs'", "Query: _select 'ana'", "invalid input for query argument $1 of 'charge'",
            "error processing query: users", "binding parameter 7", "==> Parameters of the job: 7", "<== Row: ", ": | 1|2|", "Find: the 'gold' plan", "HQL: 5 queries in 'shop'",
            "Closing statement [7]", "Named parameters: 3", "Binding variable 2 of 'charge'", "com.shop.Order{id=7, plan='gold'}", "Registering statement ['march']",
            "HHH000204: Processing PersistenceUnitInfo [name: shop]", "HHH000400: Using dialect: org.hibernate.dialect.PostgreSQLDialect",
        }) {
            assertEquals(text, clean(text));
            for (String logger : new String[] {"com.shop.App", "org.hibernate.orm.boot"}) assertEquals(text, Redact.redactItem("log", Map.of("logger", logger, "message", text), OPEN).get("message"));
        }
    }

    /** Between double quotes there is a value only when the error is of MySQL. */
    @Test
    void theErrorsOfMysql() {
        String text = "oops [select id from users where name = \"ana\"]";
        String hidden = "oops [select id from users where name = \"[redacted]\"]";
        assertEquals(hidden, Redact.redactItem("log", Map.of("message", text, "error", Map.of("errno", 1064, "sqlState", "42000")), OPEN).get("message"));
        for (Map<String, Object> other : List.<Map<String, Object>>of(Map.of("errno", 1064), Map.of("errno", 1, "sqlState", "23000", "stack", "x\n\tat oracle.jdbc.driver.T4CTTIoer11.processError(T4CTTIoer11.java:1)"),
                Map.of("errno", 42000, "sqlState", "42000", "stack", "org.h2.jdbc.JdbcSQLSyntaxErrorException: x"), Map.of("stack", Map.of("a", "mysql2")))) {
            assertEquals(text, Redact.redactItem("log", Map.of("message", text, "error", other), OPEN).get("message"), other.toString());
        }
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
