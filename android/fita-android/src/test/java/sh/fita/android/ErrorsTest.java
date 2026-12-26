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
        assertEquals("near \"[redacted]\": syntax error", SqlText.clean("near \"'ana@example.com'\": syntax error"));
        assertEquals("near \"[redacted]\": syntax error", SqlText.clean("near \"5512345\": syntax error"));
    }

    @Test
    void aGraphWhereEverythingPointsToEverythingStops() {
        List<List<Object>> all = new ArrayList<>();
        for (int i = 0; i < 30; i++) all.add(new ArrayList<>());
        for (List<Object> one : all) one.addAll(all);
        assertTimeoutPreemptively(Duration.ofSeconds(5), () -> assertNotNull(Redact.redact(all, Redact.Policy.defaults())));
    }
}
