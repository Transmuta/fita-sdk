package sh.fita.android;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNotSame;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static sh.fita.android.ClientTest.KEY;
import static sh.fita.android.ClientTest.map;

import android.app.Activity;
import android.app.Application;
import android.content.Context;
import java.io.File;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

/**
 * {@link Fita} the way the app calls it, in a fake {@code Application} and with the real network, against a
 * server on the machine itself. The Android classes here are the shell in {@code android.jar}: the real life
 * cycle is the test on the device ({@code e2e/android.sh}).
 */
@SuppressWarnings("unchecked")
class AppTest {
    @TempDir File tmp;
    final List<String> bodies = Collections.synchronizedList(new ArrayList<>());
    LocalServer server;
    FakeApp app;
    Thread.UncaughtExceptionHandler before;

    /** The app: keeps whoever follows the screens, so that the test can play Android's part. */
    static class FakeApp extends Application {
        final File dir;
        final List<ActivityLifecycleCallbacks> watching = new ArrayList<>();

        FakeApp(File dir) {
            this.dir = dir;
        }

        @Override
        public Context getApplicationContext() {
            return this;
        }

        @Override
        public File getNoBackupFilesDir() {
            return dir;
        }

        @Override
        public String getPackageName() {
            return "com.shop.app";
        }

        @Override
        public void registerActivityLifecycleCallbacks(ActivityLifecycleCallbacks callback) {
            watching.add(callback);
        }

        @Override
        public void unregisterActivityLifecycleCallbacks(ActivityLifecycleCallbacks callback) {
            watching.remove(callback);
        }
    }

    static class CheckoutActivity extends Activity {}

    static class OrderDetailActivity extends Activity {}

    @BeforeEach
    void start() throws Exception {
        before = Thread.getDefaultUncaughtExceptionHandler();
        server = new LocalServer(r -> {
            bodies.add(r.path + " " + text(r));
            if (r.path.equals("/v1/flags")) return new LocalServer.Reply(200, "{\"flags\":{\"pix\":{\"variant\":\"on\",\"value\":\"3x\"}}}");
            return new LocalServer.Reply(202, "{}");
        });
        app = new FakeApp(tmp);
    }

    @AfterEach
    void stop() throws Exception {
        Fita.close(0);
        Fita.swap(null);
        Thread.setDefaultUncaughtExceptionHandler(before);
        server.close();
    }

    static String text(LocalServer.Request r) {
        try {
            return LaneTest.text("gzip".equals(r.headers.get("content-encoding")) ? Fakes.gunzip(r.body) : r.body);
        } catch (java.io.IOException e) {
            return "could not open: " + e;
        }
    }

    FitaOptions options() {
        return new FitaOptions().key(KEY).host("http://127.0.0.1:" + server.port);
    }

    List<Map<String, Object>> items(String path) throws Exception {
        assertTrue(Fita.flush(5000));
        List<Map<String, Object>> out = new ArrayList<>();
        for (String b : new ArrayList<>(bodies)) {
            if (b.startsWith(path + " ")) out.addAll((List<Map<String, Object>>) Json.parse(b.substring(path.length() + 1), 32));
        }
        return out;
    }

    List<Map<String, Object>> errors() throws Exception {
        assertTrue(Fita.flush(5000));
        List<Map<String, Object>> out = new ArrayList<>();
        for (String b : new ArrayList<>(bodies)) {
            if (b.startsWith("/api/1/envelope/ ")) out.add((Map<String, Object>) Json.parse(b.split("\n")[2], 32));
        }
        return out;
    }

    static Object mechanism(Map<String, Object> event) {
        List<Map<String, Object>> values = (List<Map<String, Object>>) ((Map<String, Object>) event.get("exception")).get("values");
        return ((Map<String, Object>) values.get(values.size() - 1).get("mechanism")).get("type");
    }

    @Test
    void everyCallFromTheAppLeaves() throws Exception {
        Fita.init(app, options().logLevel("debug").service("shop").release("9.1").redact(new RedactOptions().fields("internal")));
        assertTrue(Fita.ready(5000) && Fita.ready());
        Fita.identify("u_4932");
        assertTrue(Fita.ready(5000));
        Fita.identify("u_4932", map("company", "Shop X"));
        Fita.debug("d");
        Fita.debug("d", map("n", 1));
        Fita.info("i");
        Fita.info("i", map("n", 2));
        Fita.warn("w");
        Fita.warn("w", map("n", 3));
        Fita.error("e");
        Fita.error("e", map("n", 4, "internal", "x"));
        Fita.track("purchased");
        Fita.track("purchased", map("revenue", 10));
        Fita.screen("checkout");
        assertNotNull(Fita.captureError(new RuntimeException("handled")));
        assertNotNull(Fita.captureError(new RuntimeException("handled"), map("order", 7)));
        assertTrue(Fita.flag("pix", false));
        assertEquals("3x", Fita.variant("pix", "1x"));
        assertTrue(Fita.flush());

        List<Map<String, Object>> logs = items("/v1/logs");
        List<Object> levels = new ArrayList<>();
        for (Map<String, Object> l : logs) levels.add(l.get("level"));
        assertEquals(List.of("debug", "debug", "info", "info", "warn", "warn", "error", "error"), levels);
        assertEquals("shop", logs.get(7).get("service"));
        assertEquals("[redacted]", logs.get(7).get("internal"));
        assertEquals("9.1", logs.get(7).get("release"));
        assertEquals(2, errors().size());
        List<Map<String, Object>> events = items("/v1/events");
        assertEquals(List.of("identify", "identify", "event", "event", "pageview", "exposure"), ClientTest.types(events));
        Fita.consent(false);
        assertTrue(Fita.close());
        assertTrue(Fita.close(10), "again, with no effect");
        assertTrue(Fita.flag("pix", false), "the last response applies");
    }

    @Test
    void screensTheLaunchAndTheBackgroundComeFromTheActivities() throws Exception {
        Fita.init(app, options());
        assertEquals(1, app.watching.size());
        Application.ActivityLifecycleCallbacks android = app.watching.get(0);
        Activity checkout = new CheckoutActivity();
        Activity order = new OrderDetailActivity();
        android.onActivityCreated(checkout, null);
        android.onActivityStarted(checkout);
        android.onActivityResumed(checkout);
        // the new screen starts before the previous one stops: the app did not leave the foreground
        android.onActivityPaused(checkout);
        android.onActivityStarted(order);
        android.onActivityResumed(order);
        android.onActivityStopped(checkout);
        android.onActivitySaveInstanceState(order, null);
        android.onActivityStopped(order);
        android.onActivityDestroyed(order);
        // back from the background: another launch, not a cold one, and the same screen does not count again
        android.onActivityStarted(order);
        android.onActivityResumed(order);
        List<Map<String, Object>> events = items("/v1/events");
        assertEquals(List.of("event", "pageview", "pageview", "event"), ClientTest.types(events));
        assertEquals(true, ((Map<String, Object>) events.get(0).get("properties")).get("cold"));
        assertEquals("/checkout", events.get(1).get("path"));
        assertEquals("/order-detail", events.get(2).get("path"));
        assertEquals(map("cold", false), events.get(3).get("properties"));
        Fita.close(2000);
        assertTrue(app.watching.isEmpty(), "turned off, nobody follows the app anymore");
    }

    @Test
    void aScreenHostDecidesWhichScreenCounts() throws Exception {
        List<String> calls = new ArrayList<>();
        FitaBridge.ScreenHost host = new FitaBridge.ScreenHost() {
            @Override
            public void created(Activity activity) {
                calls.add("created");
            }

            @Override
            public void resumed(Activity activity, String name) {
                calls.add("resumed " + name);
                if (name.equals("order-detail")) throw new IllegalStateException("broken");
            }

            @Override
            public void paused(Activity activity) {
                calls.add("paused");
            }
        };
        assertFalse(FitaBridge.onScreens(host), "before init");
        Fita.init(app, options());
        assertTrue(FitaBridge.onScreens(host));
        Application.ActivityLifecycleCallbacks android = app.watching.get(0);
        Activity checkout = new CheckoutActivity();
        android.onActivityCreated(checkout, null);
        android.onActivityStarted(checkout);
        android.onActivityResumed(checkout);
        Fita.info("already there");
        android.onActivityPaused(checkout);
        android.onActivityResumed(new OrderDetailActivity());
        assertEquals(List.of("created", "resumed checkout", "paused", "resumed order-detail"), calls);
        assertEquals("/checkout", items("/v1/logs").get(0).get("screen"), "an error on the way knows where it was");
        List<Object> paths = new ArrayList<>();
        for (Map<String, Object> e : items("/v1/events")) if ("pageview".equals(e.get("type"))) paths.add(e.get("path"));
        assertEquals(List.of("/order-detail"), paths, "the host counts, and the one that broke does not lose the screen");
        Fita.close(1000);
        assertFalse(FitaBridge.onScreens(host));
    }

    @Test
    void theUnhandledErrorLeavesAndReachesWhoeverWasThereBefore() throws Exception {
        List<Throwable> android = new ArrayList<>();
        Thread.UncaughtExceptionHandler previous = (t, e) -> android.add(e);
        Thread.setDefaultUncaughtExceptionHandler(previous);
        Fita.init(app, options());
        Thread.UncaughtExceptionHandler ours = Thread.getDefaultUncaughtExceptionHandler();
        assertNotSame(previous, ours);
        Throwable broken = new HostileInputTest.Unreadable();
        Throwable error = new IllegalStateException("unhandled crash");
        ours.uncaughtException(Thread.currentThread(), error);
        ours.uncaughtException(Thread.currentThread(), broken);
        assertEquals(List.of(error, broken), android, "the app closes as it would");
        assertEquals(2, errors().size());
        assertEquals("UncaughtExceptionHandler", mechanism(errors().get(0)));
        Fita.close(1000);
        assertSame(previous, Thread.getDefaultUncaughtExceptionHandler());
    }

    @Test
    void withNobodyBeforeTheStackGoesToStderr() {
        Thread.setDefaultUncaughtExceptionHandler(null);
        Fita.init(app, options());
        java.io.PrintStream stderr = System.err;
        java.io.ByteArrayOutputStream out = new java.io.ByteArrayOutputStream();
        System.setErr(new java.io.PrintStream(out, true));
        try {
            Thread.getDefaultUncaughtExceptionHandler().uncaughtException(new Thread("checkout"), new IllegalStateException("escaped"));
        } finally {
            System.setErr(stderr);
        }
        assertTrue(LaneTest.text(out.toByteArray()).startsWith("Exception in thread \"checkout\" java.lang.IllegalStateException: escaped"));
        // whoever came in later stays: taking ours out of the middle would take them along
        Thread.UncaughtExceptionHandler later = (t, e) -> {};
        Thread.setDefaultUncaughtExceptionHandler(later);
        Fita.close(1000);
        assertSame(later, Thread.getDefaultUncaughtExceptionHandler());
    }

    @Test
    void whatIsTurnedOffStaysOff() throws Exception {
        Fita.init(app, options().captureUncaught(false).anr(false).screens(false));
        assertSame(before, Thread.getDefaultUncaughtExceptionHandler());
        Application.ActivityLifecycleCallbacks android = app.watching.get(0);
        android.onActivityStarted(new CheckoutActivity());
        android.onActivityResumed(new CheckoutActivity());
        assertEquals(List.of("event"), ClientTest.types(items("/v1/events")), "the launch counts, and the screen does not");
    }

    @Test
    void initWithoutAContextOrWithABrokenOneDoesNotTakeTheAppDown() {
        Fita.init(null, KEY);
        Fita.info("before");
        assertNull(Fita.captureError(new RuntimeException("x")));
        assertFalse(Fita.ready(0) || Fita.flush(0));
        assertTrue(Fita.flag("x", true));
        assertEquals("f", Fita.variant("x", "f"));
        Fita.identify("u");
        Fita.track("x");
        Fita.screen("x");
        Fita.consent(true);
        assertTrue(Fita.close(), "there is nothing to turn off");
        Fita.init(new FakeApp(tmp) {
            @Override
            public Context getApplicationContext() {
                throw new HostileInputTest.Unreadable();
            }
        }, KEY);
        Fita.init(app, (FitaOptions) null);
        assertFalse(Fita.ready(0), "without the key, off");
    }

    // ----- FitaBridge -----

    @Test
    void theBridgeWithTheSdkOffDoesNothing() {
        FitaBridge.scope("u", null, "x");
        assertNull(FitaBridge.crashDir());
        assertFalse(FitaBridge.onScope(new ClientTest.Scopes()));
        assertFalse(FitaBridge.sendCrash("x", map(), List.of(), 0, map(), ""));
        FitaBridge.start(app, null);
        assertNull(FitaBridge.crashDir(), "without the key, off");
    }

    @Test
    void theBridgeOnlySendsTheCrashWithTheOuterUser() throws Exception {
        FitaBridge.start(app, options().captureUncaught(false));
        ClientTest.Scopes scopes = new ClientTest.Scopes();
        assertTrue(FitaBridge.onScope(scopes));
        java.util.HashMap<String, String> flags = new java.util.HashMap<>(Map.of("pix", "on"));
        flags.put("no-variant", null);
        FitaBridge.scope("u_4932", flags, "checkout");
        assertEquals("u_4932", ((Map<String, Object>) scopes.last().get("user")).get("id"));
        assertEquals(map("service", "com.shop.app", "flag.pix", "on", "screen", "/checkout"), scopes.last().get("tags"));
        assertTrue(FitaBridge.crashDir().isDirectory());
        assertTrue(FitaBridge.sendCrash("0".repeat(32), map("type", "SIGSEGV"), List.of(), 5, map(), "{\"user\":{\"id\":\"u_4932\"}}"));
        Application.ActivityLifecycleCallbacks android = app.watching.get(0);
        android.onActivityStarted(new CheckoutActivity());
        android.onActivityResumed(new CheckoutActivity());
        assertEquals("u_4932", ((Map<String, Object>) errors().get(0).get("user")).get("id"));
        assertTrue(items("/v1/events").isEmpty());
        FitaBridge.scope(null, null, null);
        assertEquals(map("service", "com.shop.app"), scopes.last().get("tags"));
        assertFalse(scopes.last().containsKey("user"));
    }

    @Test
    void aScopeListenerThatFailsDoesNotReachTheApp() {
        Fita.init(app, options());
        assertTrue(FitaBridge.onScope(new FitaBridge.ScopeListener() {
            @Override
            public void changed(byte[] json) {
                throw new HostileInputTest.Unreadable();
            }

            @Override
            public void closed() {
                throw new HostileInputTest.Unreadable();
            }
        }));
        Fita.identify("u_4932");
        Fita.close(1000);
        assertTrue(app.watching.isEmpty(), "what comes next in the close queue also turns off");
    }
}
