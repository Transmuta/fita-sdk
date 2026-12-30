package sh.fita.android;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTimeoutPreemptively;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static sh.fita.android.ClientTest.KEY;
import static sh.fita.android.ClientTest.map;

import android.database.sqlite.SQLiteException;
import java.io.File;
import java.sql.SQLException;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Map;
import java.util.regex.Pattern;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

/** What of an error leaves: what it carries, what it gathers, what is hidden in it, and each one only once. */
@SuppressWarnings("unchecked")
class ErrorsTest {
    @TempDir File tmp;
    final Fakes.FakeTransport net = new Fakes.FakeTransport();
    Fakes.FakePlatform device;
    Client client;

    Client start(FitaOptions options) {
        device = new Fakes.FakePlatform(new File(tmp, "fita"));
        client = new Client(device, net);
        client.init(options.key(KEY).host("http://127.0.0.1:9"));
        return client;
    }

    @AfterEach
    void close() {
        if (client != null) client.close(0);
    }

    static List<Object> values(Map<String, Object> event) {
        List<Object> out = new ArrayList<>();
        for (Map<String, Object> v : (List<Map<String, Object>>) ((Map<String, Object>) event.get("exception")).get("values")) out.add(v.get("value"));
        return out;
    }

    /** As Android throws it. The class of the JVM tests' android.jar keeps no message. */
    static final class FakeSqlite extends SQLiteException {
        private static final long serialVersionUID = 1L;
        private final String message;

        FakeSqlite(String message) {
            this.message = message;
        }

        @Override
        public String getMessage() {
            return message;
        }
    }

    // ----- each error once -----

    @Test
    void anErrorAlreadySentIsNotSentAgain() throws Exception {
        Client c = start(new FitaOptions());
        RuntimeException error = new RuntimeException("down");
        String id = c.captureError(error, null);
        assertEquals(id, c.captureError(error, map("order", 1)));
        // reported, thrown again inside another, and handled by nobody: it is the same failure
        c.uncaught(new IllegalStateException("wrapped", error));
        c.anr(error);
        // another that only looks like it is another
        String other = c.captureError(new RuntimeException("down"), null);
        assertNotEquals(id, other);
        // and one that wraps it, handled, says something of its own
        assertNotNull(c.captureError(new IllegalStateException("retry failed", error), null));
        assertTrue(c.flush(5000));
        assertEquals(3, net.errors().size());
    }

    @Test
    void theErrorsAlreadySentDoNotStayInMemory() throws Exception {
        IdentityMemory<String> memory = new IdentityMemory<>();
        for (int i = 0; i < 200; i++) memory.put(new RuntimeException("e" + i), "id");
        for (int i = 0; i < 50 && memory.size() > 10; i++) {
            System.gc();
            Thread.sleep(20);
            memory.put(new RuntimeException("again"), "id");
        }
        assertTrue(memory.size() <= 60, "still there: " + memory.size());
    }

    @Test
    void anErrorTheAppIgnoresIsNotSent() throws Exception {
        Client c = start(new FitaOptions().ignoreErrors("SocketTimeout", null, "").ignoreErrors(Pattern.compile("^HTTP 40[14]$")));
        assertTrue(device.printedText().contains("ignoreErrors takes texts and expressions"), device.printedText());
        assertNull(c.captureError(new java.net.SocketTimeoutException("timeout"), null));
        assertNull(c.captureError(new RuntimeException("HTTP 404"), null));
        c.uncaught(new RuntimeException("HTTP 401"));
        assertNotNull(c.captureError(new RuntimeException("HTTP 500", new java.net.SocketTimeoutException("timeout")), null));
        assertTrue(c.flush(5000));
        assertEquals(1, net.errors().size());
    }

    @Test
    void theDialogOfAnAppThatClosedIsNotAHang() throws Exception {
        Client c = start(new FitaOptions());
        Thread.UncaughtExceptionHandler before = Thread.getDefaultUncaughtExceptionHandler();
        try {
            // Android's part: it shows the dialog, with the main thread waiting, and the watchdog notices
            Thread.setDefaultUncaughtExceptionHandler((t, e) -> c.anr(new ApplicationNotResponding(5000, null)));
            Hooks.uncaught(c);
            Thread.getDefaultUncaughtExceptionHandler().uncaughtException(Thread.currentThread(), new RuntimeException("crash"));
            assertTrue(c.flush(5000));
            assertEquals(1, net.errors().size());
            // an app that swallows the error and carries on can still hang later
            c.anr(new ApplicationNotResponding(5000, null));
            assertTrue(c.flush(5000));
            assertEquals(2, net.errors().size());
        } finally {
            Thread.setDefaultUncaughtExceptionHandler(before);
        }
    }

    // ----- what it carries -----

    @Test
    void capturingNothingSaysSo() throws Exception {
        Client c = start(new FitaOptions());
        assertNotNull(c.captureError(null, map("order", 1)));
        assertTrue(c.flush(5000));
        assertEquals(Arrays.asList("No error was given (null)"), values(net.errors().get(0)));
    }

    @Test
    void theSuppressedErrorsGoWithIt() throws Exception {
        Client c = start(new FitaOptions());
        RuntimeException error = new RuntimeException("write failed", new IllegalStateException("disk full"));
        error.addSuppressed(new IllegalStateException("close failed too"));
        // what the coroutines hang on an error, without a message and without a stack
        RuntimeException note = new RuntimeException();
        note.setStackTrace(new StackTraceElement[0]);
        error.addSuppressed(note);
        c.captureError(error, null);
        SQLException batch = new SQLException("first", "23505", 0);
        batch.setNextException(new SQLException("second"));
        c.captureError(batch, null);
        assertTrue(c.flush(5000));
        List<List<Object>> sent = new ArrayList<>();
        for (Map<String, Object> e : net.errors()) sent.add(values(e));
        assertTrue(sent.contains(Arrays.asList("disk full", "close failed too", "write failed")), sent.toString());
        assertTrue(sent.contains(Arrays.asList("second", "first")), sent.toString());
    }

    @Test
    void anErrorThatGathersItselfDoesNotLoop() {
        RuntimeException a = new RuntimeException("a");
        RuntimeException b = new RuntimeException("b", a);
        a.addSuppressed(b);
        assertEquals(2, Errors.exceptionValues(b).size());
        assertNotNull(Errors.field(b));
        assertNotNull(ErrorDetails.of(b));
        RuntimeException wide = new RuntimeException("wide");
        for (int i = 0; i < 500; i++) wide.addSuppressed(new RuntimeException("s" + i));
        List<Map<String, Object>> values = Errors.exceptionValues(wide);
        assertEquals(10, values.size());
        assertEquals("wide", values.get(9).get("value"));
    }

    /** Like Google's ApiException and Retrofit's HttpException, whose status is in {@code code()}. */
    public static final class HttpException extends RuntimeException {
        private static final long serialVersionUID = 1L;

        public int code() {
            return 503;
        }

        public String getErrorCode() {
            throw new IllegalStateException("the app's getter broke");
        }

        public Object getTable() {
            return new Object();
        }
    }

    @Test
    void theDetailsGoInTheEventAndTheAppsFieldsWin() throws Exception {
        Client c = start(new FitaOptions());
        c.captureError(new RuntimeException("failed", new HttpException()), map("order", 7));
        c.captureError(new SQLException("duplicate", "23505", 1062), map("error.errno", "mine"));
        assertTrue(c.flush(5000));
        List<Object> extras = new ArrayList<>();
        for (Map<String, Object> e : net.errors()) extras.add(e.get("extra"));
        assertTrue(extras.contains(map("error.statusCode", 503L, "order", 7L)), extras.toString());
        assertTrue(extras.contains(map("error.sqlState", "23505", "error.errno", "mine")), extras.toString());
    }

    @Test
    void anErrorAmongTheFieldsCarriesItsCauseItsDetailsAndTheErrorsInside() throws Exception {
        Client c = start(new FitaOptions());
        RuntimeException error = new RuntimeException("did not save",
                new FakeSqlite("UNIQUE constraint failed: users.email (code 2067 SQLITE_CONSTRAINT_UNIQUE[2067])"));
        error.addSuppressed(new IllegalStateException("rollback failed"));
        c.log("error", "saving", map("error", error));
        assertTrue(c.flush(5000));
        Map<String, Object> e = (Map<String, Object>) net.items("/v1/logs").get(0).get("error");
        assertEquals("did not save", e.get("message"));
        assertTrue(((String) e.get("stack")).contains("ErrorsTest"));
        Map<String, Object> cause = (Map<String, Object>) e.get("cause");
        assertEquals("SQLITE_CONSTRAINT_UNIQUE", cause.get("code"));
        assertEquals(2067L, cause.get("errno"));
        assertEquals("rollback failed", ((List<Map<String, Object>>) e.get("errors")).get(0).get("message"));
    }

    // ----- what is hidden -----

    static final String SQL = "near \"FORM\": syntax error (code 1 SQLITE_ERROR): , while compiling: "
            + "SELECT * FORM users\nWHERE email = 'ana@example.com' AND name = 'Ana'";

    @Test
    void theSqlOfADatabaseErrorNeverLeaves() throws Exception {
        Client c = start(new FitaOptions());
        c.captureError(new RuntimeException("could not load: " + SQL, new FakeSqlite(SQL)), null);
        c.captureError(new FakeSqlite("unrecognized token: \"'Brien', 'ana@example.com')\" (code 1): , while compiling: INSERT"), null);
        c.log("error", "query failed: " + SQL, map("error", new FakeSqlite(SQL), "text", SQL));
        c.log("info", "near \"the ana@example.com store\", while waiting", null);
        assertTrue(c.flush(5000));
        String all = net.errors() + " " + net.items("/v1/logs").get(0);
        assertFalse(all.contains("ana@example.com"), all);
        assertFalse(all.contains("Brien"), all);
        assertTrue(all.contains("near \"FORM\": syntax error (code 1 SQLITE_ERROR): , while compiling: [redacted]"), all);
        // the stack after the SQL stays
        assertTrue(((Map<String, Object>) net.items("/v1/logs").get(0).get("error")).get("stack").toString().contains("[redacted]\n\tat "), all);
        assertTrue(all.contains("error.code=SQLITE_ERROR"), all);
        // and the rest of the texts, as they came
        assertEquals("near \"the ana@example.com store\", while waiting", net.items("/v1/logs").get(1).get("message"));
    }

    @Test
    void theSqlIsHiddenInTimeProportionalToTheText() {
        String many = "while compiling: near \"unrecognized token: \"".repeat(2000);
        long start = System.nanoTime();
        for (int i = 0; i < 20; i++) SqlText.clean(many);
        long ms = (System.nanoTime() - start) / 20_000_000;
        assertTrue(ms < 50, ms + " ms");
        assertEquals("near \"[redacted]\": syntax error", DriverText.clean("near \"'ana@example.com'\": syntax error"));
        assertEquals("near \"[redacted]\": syntax error", DriverText.clean("near \"5512345\": syntax error"));
        assertEquals("unrecognized token: \"[redacted]\"", DriverText.clean("unrecognized token: \"'ana\""));
        assertEquals("unrecognized token: \"[redacted]\" (code 1): x", DriverText.clean("unrecognized token: \"'a \"b\"\nana\" (code 1): x"));
    }

    @Test
    void whatADriverWritesLeavesByNoPath() throws Exception {
        Client c = start(new FitaOptions().redact(new RedactOptions().patterns(false).allow("password")));
        for (String text : new String[] {"connect failed: postgres://shop:test@db.example/shop", "Duplicate entry 'ana@example.com' for key 'users.email'",
            "duplicate key\nDETAIL:  Key (email)=(ana@example.com) already exists.",
            "SqliteError: insert into people (email, phone) values ('ana@example.com', 5550042) - UNIQUE constraint failed: people.email"}) {
            c.log("info", text, null);
            c.log("info", "not saved", map("reason", text, text, Arrays.asList(text)));
            c.log("error", "not saved", map("error", new IllegalStateException("not saved: " + text, new RuntimeException(text))));
            c.captureError(new IllegalStateException("not saved: " + text, new RuntimeException(text)), map("reason", text));
            c.track("failed", map("reason", text));
        }
        assertTrue(c.flush(5000));
        assertEquals(12, net.items("/v1/logs").size());
        assertEquals(4, net.errors().size());
        for (Fakes.Sent s : net.sent) assertFalse(s.body.contains("ana@example.com") || s.body.contains(":test") || s.body.contains("5550042"), s.body);
        assertEquals("connect failed: postgres://shop:[redacted]@db.example/shop", net.items("/v1/logs").get(0).get("message"));
        assertTrue(net.errors().toString().contains("Duplicate entry '[redacted]' for key 'users.email'"));
    }

    @Test
    void theLinesOfTheServerAndTheStatementsBesidesTheContract() {
        Redact.Policy open = new Redact.Policy(null, null, null, false);
        for (String[] k : new String[][] {
            {"x\nLÍNEA 12: 'ana'\nHINT:  y", "x\nLÍNEA 12: [redacted]\nHINT:  y"},
            {"x\nDETAIL:  ana\nand ana\n  ana\nCaused by: y", "x\nDETAIL:  [redacted]\nCaused by: y"},
            {"x\nDETAIL:  ana\nABCDEFGHIJKLM: ana\nLINE ana: x\n\t... 3 more", "x\nDETAIL:  [redacted]\n\t... 3 more"},
            {"x\nLINE : y", "x\nLINE : y"}, {"x\nLINE 1234567890: y", "x\nLINE 1234567890: y"},
            {"Update users set name = 'D\\'Ana' where id = '7' - oops", "Update users set name = '[redacted]' where id = '[redacted]' - oops"},
            {" delete  from users where name = 'ana' - oops 'x'", " delete  from users where name = '[redacted]' - oops 'x'"},
            {"update a\nset x = 'x' - done", "update a\nset x = '[redacted]' - done"}, {"update a\nb set x = 'x' - done", "update a\nb set x = '[redacted]' - done"}, {"update a\nb c set x = 'x' - done", "update a\nb c set x = 'x' - done"},
            {"x\\nDETAIL:  Key (a)=(ana) already exists.\\nSTATEMENT:  ana\\n  at y", "x\\nDETAIL:  Key (a)=([redacted]) already exists.\\nSTATEMENT:  [redacted]\\n  at y"},
            {"http://shop:pass\nword@db", "http://shop:pass\nword@db"}, {"http://shop:pass \"word@db", "http://shop:pass \"word@db"},
            {"http://shop:a " + "b".repeat(98) + "@db", "http://shop:[redacted]@db"}, {"http://shop:a " + "b".repeat(99) + "@db", "http://shop:a " + "b".repeat(99) + "@db"},
            {" (" + "a".repeat(995) + ")=(ana)", " (" + "a".repeat(995) + ")=([redacted])"}, {" (" + "a".repeat(996) + ")=(ana)", " (" + "a".repeat(996) + ")=(ana)"},
            {"E('x\\nparams: ana')", "E('x\\nparams: [redacted]"},
            {"malformed record literal: \"(ana\"", "malformed record literal: \"[redacted]\""},
            {"Duplicate entry 'ana\nana' for key 'x'", "Duplicate entry '[redacted]' for key 'x'"}, {"Duplicate entry 'ana", "Duplicate entry '[redacted]"},
            {"x\\n[SQL: select 'ana']\\n(it's y's)", "x\\n[SQL: select '[redacted]']\\n(it's y's)"},
            {"Key (a\nb)=(ana)", "Key (a\nb)=(ana)"},
            {"column \"a-b $c.d\" does not exist", "column \"a-b $c.d\" does not exist"}, {"column \"" + "a".repeat(301) + "\" does not exist", "column \"[redacted]\" does not exist"},
            {"SQL [select '\\'ana'], 'b'", "SQL [select '[redacted]'], 'b'"}, {"SQL [select 'ana'é' ], 'b'", "SQL [select '[redacted]' ], 'b'"},
            {"SQL [select 'ana]; x…", "SQL [select '[redacted]"}, {"SQL [select '[redacted]", "SQL [select '[redacted]"},
            {"SQL [select 'ana\\' b'], 'b'", "SQL [select '[redacted]'[redacted]'"}, {"SQL [select 'ana'5'], 'b'", "SQL [select '[redacted]'], 'b'"},
            {"Failed query: select 'ana] x", "Failed query: select '[redacted]"}, {"[x] [WITH a as (select 'ana') b]", "[x] [WITH a as (select '[redacted]') b]"},
            {"[x] [update a set b = 'ana'] [update c set d = 'ana']", "[x] [update a set b = '[redacted]'] [update c set d = '[redacted]']"},
            {"x\nDETAIL:  [redacted]\nand more", "x\nDETAIL:  [redacted]\nand more"},
            {"SQL [select 'ana b] x", "SQL [select '[redacted]] x"}, {"SQL [select 'ana", "SQL [select '[redacted]"},
            {"SQL [select \"" + "a".repeat(300) + "\"]", "SQL [select \"" + "a".repeat(300) + "\"]"}, {"SQL [select \"" + "a".repeat(301) + "\"]", "SQL [select \"[redacted]\"]"},
            {"SQL [a [b] 'ana'] 'b'", "SQL [a [b] '[redacted]'] 'b'"}, {"executing SQL ['b']", "executing SQL ['b']"},
            {"[SQL: select 'a ]\nana']\n'b'", "[SQL: select '[redacted]']\n'b'"}, {"[SQL: 'a']\n'b' [SQL: 'c']\n'd'", "[SQL: '[redacted]']\n'b' [SQL: '[redacted]']\n'd'"},
            {"Failed query: select 'ana'\\nparams: 7", "Failed query: select '[redacted]'\\nparams: [redacted]"}, {"### SQL: select 'ana'\\n### 'b'", "### SQL: select '[redacted]'\\n### 'b'"},
            {"x:\n" + " ".repeat(20) + "select 'ana'", "x:\n" + " ".repeat(20) + "select '[redacted]'"}, {"x:\n" + " ".repeat(21) + "select 'b'", "x:\n" + " ".repeat(21) + "select 'b'"},
            {"x:\nupdate " + "a".repeat(300) + " set b = 'ana'", "x:\nupdate " + "a".repeat(300) + " set b = '[redacted]'"}, {"x:\nupdate " + "a".repeat(301) + " set b = 'c'", "x:\nupdate " + "a".repeat(301) + " set b = 'c'"},
            {"x:\nupdate a\nb:\nupdate c set d = 'ana'", "x:\nupdate a\nb:\nupdate c set d = '[redacted]'"}, {"[x] [update a set b = 'ana'] [update c 'd']", "[x] [update a set b = '[redacted]'] [update c '[redacted]']"},
            {"invalid value \\\"ana\\\" for \\\"YYYY\\\"", "invalid value \\\"[redacted]\\\" for \\\"YYYY\\\""}, {"Bad value for type " + "a".repeat(298) + " : ana", "Bad value for type " + "a".repeat(298) + " : ana"},
            {" started at position 7 in SQL select 'ana", " started at position 7 in SQL [redacted]"}, {"x (SQL: select ana", "x (SQL: [redacted]"},
            {"update 'x' - done", "update 'x' - done"}, {"insert 'x' - done", "insert 'x' - done"}, {"delete 'x' - done", "delete 'x' - done"},
        }) {
            assertEquals(k[1], Redact.redactText(k[0], open));
        }
    }

    @Test
    void aBeginningOverAndOverTakesTimeProportionalToTheText() {
        Redact.Policy open = new Redact.Policy(null, null, null, false);
        for (String piece : new String[] {"a://b:c@", "a://b:c@d@", "invalid input syntax for ", "invalid input syntax for : \\\\\"", " at or near \"",
            "Failing row contains ()x", "dup key: {", "[parameters: ", "\nLINE 1: x", "\n   ", "update x ", ")=(", " (a)=(b\n", "Duplicate entry '", "\\nDETAIL:  x", "column \"", "a://b:c d", "near \"a\"", "[SQL: '",
            "SQL ['a'", "SQL [\"é", "SQL ['a]; ", ":\nupdate a", "] [update a ", "[SQL: \"a b", "Failed query: ", " (SQL: ", "Bad value for type ", " in SQL "}) {
            String text = piece.repeat(32_000 / piece.length());
            long best = Long.MAX_VALUE;
            for (int i = 0; i < 3; i++) {
                long start = System.nanoTime();
                Redact.redactText(text, open);
                best = Math.min(best, (System.nanoTime() - start) / 1_000_000);
            }
            assertTrue(best <= 50, piece + ": " + best + " ms");
        }
        // the end of a value that has none is only looked for once
        String endless = " value: '".repeat(100_000);
        assertTimeoutPreemptively(Duration.ofSeconds(2), () -> DriverText.clean(endless));
    }

    @Test
    void aGraphWhereEverythingPointsToEverythingStops() {
        List<List<Object>> all = new ArrayList<>();
        for (int i = 0; i < 30; i++) all.add(new ArrayList<>());
        for (List<Object> one : all) one.addAll(all);
        assertTimeoutPreemptively(Duration.ofSeconds(5), () -> assertNotNull(Redact.redact(all, Redact.Policy.defaults())));
    }
}
