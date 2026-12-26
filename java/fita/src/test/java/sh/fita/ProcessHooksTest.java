package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.ByteArrayOutputStream;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

/** An unhandled error in a process that goes on (those that end are in {@link ProcessTest}), and the client's life cycle. */
class ProcessHooksTest {
    final List<String> app = Collections.synchronizedList(new ArrayList<>());
    Thread.UncaughtExceptionHandler before;
    PrintStream stderr;
    ByteArrayOutputStream err;
    FakeIngest ingest;

    @BeforeEach
    void setUp() throws Exception {
        before = Thread.getDefaultUncaughtExceptionHandler();
        stderr = System.err;
        err = new ByteArrayOutputStream();
        ingest = new FakeIngest();
    }

    @AfterEach
    void tearDown() {
        Thread.setDefaultUncaughtExceptionHandler(before);
        System.setErr(stderr);
        ingest.close();
    }

    Client start(FitaOptions o) {
        Client c = new Client(new PrintStream(err, true, StandardCharsets.UTF_8), name -> null);
        c.init(o.key(ClientTest.KEY).host(ingest.url).julBridge(false).metrics(false));
        return c;
    }

    static void crash(Throwable error) throws Exception {
        Thread t = new Thread(() -> CarryingExecutorTest.sneak(error), "worker");
        t.start();
        t.join();
    }

    @Test
    void theHandlerTheAppAlreadyHadStillDecidesAndComesBackOnClose() throws Exception {
        Thread.UncaughtExceptionHandler mine = (t, e) -> app.add(t.getName() + ": " + e.getMessage());
        Thread.setDefaultUncaughtExceptionHandler(mine);
        Client c = start(new FitaOptions().flushOnExit(false));
        crash(new IllegalStateException("crashed"));
        assertEquals(List.of("worker: crashed"), app);
        // without the exit hook, the handler itself is what waits for the request
        assertEquals(1, ingest.errors().size());
        c.close(500);
        assertSame(mine, Thread.getDefaultUncaughtExceptionHandler());
    }

    @Test
    void withoutAHandlerItWritesLikeJavaAndTheHandlerTheAppPutLaterStaysOnClose() throws Exception {
        Thread.setDefaultUncaughtExceptionHandler(null);
        Client c = start(new FitaOptions().flushOnExit(false).release("v1"));
        System.setErr(new PrintStream(err, true, StandardCharsets.UTF_8));
        crash(new IllegalStateException("crashed"));
        String written = err.toString(StandardCharsets.UTF_8);
        assertTrue(written.startsWith("Exception in thread \"worker\" java.lang.IllegalStateException: crashed\n\tat "), written);
        crash(new HostileInputTest.Unreadable()); // what cannot be written stays unwritten
        Thread.UncaughtExceptionHandler later = (t, e) -> {};
        Thread.setDefaultUncaughtExceptionHandler(later);
        c.close(500);
        assertSame(later, Thread.getDefaultUncaughtExceptionHandler());
    }

    @Test
    void theDisabledClientAnswersEverythingWithoutDoingAnything() {
        Client never = new Client(null, name -> null);
        assertFalse(never.ready(5000));
        assertEquals("x", never.variant("color", "x"));
        assertTrue(never.flag("new-flow", true));
        assertFalse(never.measuresRequests());
        never.request("GET", "/", 200, 0.1);
        never.identify("u_1", Map.of());
        never.fromLogger("info", "x", null, "app", 0, null);
        assertNull(never.captureUnhandled(new IllegalStateException(), null, null));
        assertNull(never.withUser("u_1", null, null));
        assertTrue(never.flush(10));
        assertTrue(never.close(10));
        never.init(null);
        assertFalse(never.isActive(), "after close, it does not turn on again");
    }

    @Test
    void theEnvironmentTheAppDoesNotLetReadIsAnEmptyOne() {
        Client c = new Client(new PrintStream(err, true, StandardCharsets.UTF_8), name -> {
            throw new SecurityException(name);
        });
        c.init(new FitaOptions().key(ClientTest.KEY).host(ingest.url).julBridge(false).flushOnExit(false).captureUncaught(false).metrics(false));
        assertTrue(c.isActive());
        c.close(100);
    }

    @Test
    void aStderrThatBreaksDoesNotReachTheApp() {
        Client c = new Client(new PrintStream(err) {
            @Override
            public void println(String s) {
                throw new IllegalStateException("closed console");
            }
        }, name -> null);
        c.init(null); // without a key: it warns, and the warning breaks
        assertFalse(c.isActive());
    }
}
