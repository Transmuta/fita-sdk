package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.ByteArrayOutputStream;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.Callable;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.Function;
import java.util.function.Supplier;
import java.util.logging.Handler;
import java.util.logging.Logger;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

/** What the integration packages use: library logs, the error only once, the user on another thread, and the new options. */
@SuppressWarnings("unchecked")
class IntegrationTest {
    static final String KEY = ClientTest.KEY;

    FakeIngest ingest;
    ByteArrayOutputStream err;
    Map<String, String> env;
    Client client;

    @BeforeEach
    void setUp() throws Exception {
        ingest = new FakeIngest();
        err = new ByteArrayOutputStream();
        env = new HashMap<>();
    }

    @AfterEach
    void tearDown() {
        if (client != null) client.close(500);
        ingest.close();
        Bridge.tracingBox().set(null);
    }

    Client start(FitaOptions o) {
        client = new Client(new PrintStream(err, true, StandardCharsets.UTF_8), env::get);
        client.init(o);
        return client;
    }

    FitaOptions options() {
        return new FitaOptions().key(KEY).host(ingest.url).julBridge(false).flushOnExit(false).captureUncaught(false).service("checkout").release("v1");
    }

    String warnings() {
        return err.toString(StandardCharsets.UTF_8);
    }

    @Test
    void aLogFromALibraryGoesWithItsLoggerFieldsAndErrorButNotWhatTheSdkWrites() throws Exception {
        Client c = start(options());
        c.withUser("u_1", null, () -> {
            c.fromLogger("warn", "order 7 late", Map.of("order", 7, "senha", "x"), "app.Orders", 1_700_000_000_000L,
                    new IllegalStateException("full queue"));
            return null;
        });
        c.fromLogger("info", "from the SDK itself", null, "sh.fita.Client", System.currentTimeMillis(), null);
        Thread own = Threads.daemon(() -> c.fromLogger("info", "from the SDK's thread", null, "jdk.httpclient", System.currentTimeMillis(), null), "fita-x");
        own.start();
        own.join();
        c.fromLogger("trace", "a level Fita does not have", null, "app", System.currentTimeMillis(), null);
        c.flush(3000);
        List<Map<String, Object>> items = ingest.items("/v1/logs");
        assertEquals(1, items.size(), items.toString());
        Map<String, Object> log = items.get(0);
        assertEquals("order 7 late", log.get("message"));
        assertEquals("warn", log.get("level"));
        assertEquals("app.Orders", log.get("logger"));
        assertEquals("u_1", log.get("user_id"));
        assertEquals(7L, log.get("order"));
        assertEquals("[redacted]", log.get("senha"));
        assertEquals("2023-11-14T22:13:20.000Z", log.get("dt"));
        assertEquals("full queue", ((Map<String, Object>) log.get("error")).get("message"));
    }

    @Test
    void withALogLibraryAndTheJulToSlf4jBridgeTheJulRecordDoesNotGoTwice() throws Exception {
        Client c = start(options().julBridge(true));
        Logger root = Logger.getLogger("");
        Handler bridge = new org.slf4j.bridge.SLF4JBridgeHandler();
        root.addHandler(bridge);
        try {
            Logger.getLogger("app").info("before the library");
            c.logLibrary(true);
            Logger.getLogger("app").info("with the library: it arrives that way");
            c.logLibrary(false);
            root.removeHandler(bridge);
            c.logLibrary(true);
            Logger.getLogger("app").info("without the bridge: sent through JUL");
            c.logLibrary(false);
        } finally {
            root.removeHandler(bridge);
        }
        c.flush(3000);
        List<String> messages = new ArrayList<>();
        for (Map<String, Object> i : ingest.items("/v1/logs")) messages.add((String) i.get("message"));
        assertEquals(List.of("before the library", "without the bridge: sent through JUL"), messages);
    }

    @Test
    void theSameErrorGoesOnceWhicheverWayItCame() throws Exception {
        Client c = start(options());
        RuntimeException cause = new IllegalStateException("database timeout");
        RuntimeException err = new RuntimeException("gateway down", cause);
        String id = c.captureUnhandled(err, "spring", null);
        assertNotNull(id);
        assertEquals(id, c.captureUnhandled(err, "spring", null), "the same error, again: the event is the earlier one");
        assertEquals(id, c.captureError(err, null), "the app's captureError too");
        assertEquals(id, c.captureUnhandled(new RuntimeException("Request processing failed", err), "servlet", null),
                "a wrapper of the error already sent");
        // what the app sends is marked: the automatic path after it does not repeat
        RuntimeException handled = new RuntimeException("handled by the app");
        assertEquals(c.captureError(handled, null), c.captureUnhandled(handled, "spring", null));
        assertNotNull(c.captureUnhandled(new RuntimeException("other"), "spring", null));
        c.flush(3000);
        assertEquals(3, ingest.waitFor("/api/1/envelope/", 3, 5000).size());
        Thread.sleep(200);
        assertEquals(3, ingest.at("/api/1/envelope/").size());
        // the errors go together, and arrive in any order
        String body = ingest.at("/api/1/envelope/").stream().map(r -> r.body).filter(b -> b.contains("gateway down")).findFirst().orElseThrow();
        assertTrue(body.contains("\"mechanism\":{\"type\":\"spring\",\"handled\":false}"), body);
    }

    @Test
    void theWrappedTaskCarriesThePersonAndTheFlagsToAnotherThread() throws Exception {
        Client c = start(options());
        People.Carried[] carried = new People.Carried[1];
        c.withUser("u_9", null, () -> {
            carried[0] = c.people().carry();
            return null;
        });
        assertNull(c.people().copy(), "outside withUser, nobody");
        String[] seen = new String[2];
        Thread t = new Thread(() -> {
            try {
                carried[0].call(() -> {
                    seen[0] = c.people().current().id();
                    c.log("info", "on the other thread", null);
                    return null;
                });
                Scope after = c.people().current();
                seen[1] = after == null ? "nobody" : after.id();
            } catch (Exception e) {
                throw new AssertionError(e);
            }
        });
        t.start();
        t.join();
        assertEquals("u_9", seen[0]);
        assertEquals("nobody", seen[1], "the user leaves the thread at the end of the task");
        c.flush(3000);
        assertEquals("u_9", ingest.items("/v1/logs").get(0).get("user_id"));
    }

    @Test
    void theTaskErrorPassesAsItCameAndAPersonOnThePoolThreadIsRestored() throws Exception {
        Client c = start(options());
        People.Carried none = c.people().carry();
        c.withUser("u_pool", null, () -> {
            Exception e = assertThrows(java.io.IOException.class, () -> none.call(() -> {
                assertNull(c.people().copy(), "a task without a user runs without one, even on a thread that had one");
                throw new java.io.IOException("disk");
            }));
            assertEquals("disk", e.getMessage());
            assertEquals("u_pool", c.people().current().id());
            return null;
        });
    }

    @Test
    void theWrapTakesTheTracingContextAndADefectThereDoesNotReachTheTask() throws Exception {
        Client c = start(options());
        AtomicReference<String> inside = new AtomicReference<>();
        ThreadLocal<String> ctx = new ThreadLocal<>();
        ctx.set("trace-1");
        Map<String, Object> link = new HashMap<>();
        link.put("capture", (Supplier<Function<Supplier<Object>, Object>>) () -> {
            String captured = ctx.get();
            return body -> {
                String before = ctx.get();
                ctx.set(captured);
                try {
                    return body.get();
                } finally {
                    ctx.set(before);
                }
            };
        });
        Bridge.tracingBox().set(link);
        People.Carried carried = c.people().carry();
        Thread t = new Thread(() -> {
            try {
                carried.call(() -> {
                    inside.set(ctx.get());
                    return null;
                });
            } catch (Exception e) {
                throw new AssertionError(e);
            }
        });
        t.start();
        t.join();
        assertEquals("trace-1", inside.get());

        Map<String, Object> broken = new HashMap<>();
        broken.put("capture", (Supplier<Function<Supplier<Object>, Object>>) () -> body -> {
            throw new IllegalStateException("defect in tracing");
        });
        Bridge.tracingBox().set(broken);
        assertEquals("ran", c.people().carry().call(() -> "ran"));
    }

    @Test
    void fitaWrapAndTheExecutorDecoratorTakeThePerson() throws Exception {
        // through Fita, without turning it on: the user applies even with the SDK off
        java.util.concurrent.ExecutorService pool = Fita.wrap(java.util.concurrent.Executors.newSingleThreadExecutor());
        try {
            String[] got = new String[3];
            Fita.withUser("u_exec", () -> {
                try {
                    got[0] = pool.submit(() -> FitaIntegration.userId()).get();
                    got[1] = pool.submit(Fita.wrap((Callable<String>) FitaIntegration::userId)).get();
                    Runnable r = Fita.wrap((Runnable) () -> got[2] = FitaIntegration.userId());
                    Thread t = new Thread(r);
                    t.start();
                    t.join();
                } catch (Exception e) {
                    throw new AssertionError(e);
                }
            });
            assertEquals("u_exec", got[0]);
            assertEquals("u_exec", got[1]);
            assertEquals("u_exec", got[2]);
            assertNull(pool.submit(() -> FitaIntegration.userId()).get(), "outside withUser, nobody");
            assertNull(Fita.wrap((Runnable) null));
            Supplier<String> s = Fita.wrap((Supplier<String>) () -> "value");
            assertEquals("value", s.get());
        } finally {
            pool.shutdownNow();
        }
    }

    @Test
    void theRegionOfTheKeyWinsAndTheOtherOneWarns() throws Exception {
        start(options().host(null).region("us").key(KEY).enabled(true));
        assertTrue(warnings().contains("the key is from the region br"), warnings());
        client.close(100);
        client = null;
        err.reset();
        start(options().region("xx"));
        assertTrue(warnings().contains("the region xx does not exist"), warnings());
        client.close(100);
        client = null;
        err.reset();
        start(options().region("BR"));
        assertEquals("", warnings());
    }

    @Test
    void theBatchHasTheDefaultAsCeilingAndAnOutOfRangeValueBecomesTheLimit() throws Exception {
        Client c = start(options().batch(new BatchOptions().interval(Duration.ofMillis(1)).maxItems(2).maxBytes(10_000_000)));
        assertTrue(warnings().contains("the interval goes from 0.1 s to 60 s"), warnings());
        assertTrue(warnings().contains("the maximum bytes go from 1 KB to 1 MB"), warnings());
        assertFalse(warnings().contains("the maximum items"), warnings());
        for (int i = 0; i < 4; i++) c.log("info", "log " + i, null);
        // two items per batch: four logs are sent in two requests, without waiting for the interval
        assertEquals(2, ingest.waitFor("/v1/logs", 2, 3000).size());
        for (FakeIngest.Received r : ingest.at("/v1/logs")) assertEquals(2, ((List<Object>) r.json()).size());
    }

    @Test
    void theSampleRateGoesToTheTracingPackageAndTheEnvironmentWins() throws Exception {
        start(options().sampleRate(0.25));
        Supplier<Double> rate = (Supplier<Double>) ((Map<String, Object>) Bridge.sinkBox().get()).get("sampleRate");
        assertEquals(0.25, rate.get());
        client.close(100);
        env.put("FITA_SAMPLE_RATE", "0.5");
        start(options().sampleRate(0.25));
        rate = (Supplier<Double>) ((Map<String, Object>) Bridge.sinkBox().get()).get("sampleRate");
        assertEquals(0.5, rate.get());
        client.close(100);
        env.remove("FITA_SAMPLE_RATE");
        start(options().sampleRate(3));
        rate = (Supplier<Double>) ((Map<String, Object>) Bridge.sinkBox().get()).get("sampleRate");
        assertEquals(1.0, rate.get());
        assertTrue(warnings().contains("sampleRate goes from 0 to 1"), warnings());
        client.close(100);
        start(options());
        rate = (Supplier<Double>) ((Map<String, Object>) Bridge.sinkBox().get()).get("sampleRate");
        assertTrue(rate.get().isNaN(), "when nobody says, the tracing package's applies");
    }

    @Test
    void theServiceComesFromOtelServiceNameWhenNobodySaid() throws Exception {
        env.put("OTEL_SERVICE_NAME", "payments");
        Client c = start(options().service(null));
        c.log("info", "hi", null);
        c.flush(3000);
        assertEquals("payments", ingest.items("/v1/logs").get(0).get("service"));
        client.close(100);
        client = null;
        env.put("FITA_SERVICE", "checkout-env");
        c = start(options().service(null));
        c.log("info", "hi", null);
        c.flush(3000);
        assertEquals("checkout-env", ingest.items("/v1/logs").get(1).get("service"));
    }

    @Test
    void theAppNameComesFromTheManifestOfTheMainJar() throws Exception {
        java.nio.file.Path dir = java.nio.file.Files.createTempDirectory("fita-manifest");
        java.nio.file.Path jar = dir.resolve("shop.jar");
        java.util.jar.Manifest m = new java.util.jar.Manifest();
        m.getMainAttributes().put(java.util.jar.Attributes.Name.MANIFEST_VERSION, "1.0");
        m.getMainAttributes().put(java.util.jar.Attributes.Name.IMPLEMENTATION_TITLE, "shop-api");
        try (java.util.jar.JarOutputStream out = new java.util.jar.JarOutputStream(java.nio.file.Files.newOutputStream(jar), m)) {
            out.putNextEntry(new java.util.zip.ZipEntry("x.txt"));
            out.write(1);
        }
        String before = System.getProperty("sun.java.command");
        try {
            System.setProperty("sun.java.command", jar + " --port 8080");
            assertEquals("shop-api", MainJar.title());
            System.setProperty("sun.java.command", dir.resolve("missing.jar").toString());
            assertNull(MainJar.title());
            System.setProperty("sun.java.command", "org.junit.Missing");
            assertNull(MainJar.title());
        } finally {
            if (before == null) System.clearProperty("sun.java.command");
            else System.setProperty("sun.java.command", before);
            java.nio.file.Files.deleteIfExists(jar);
            java.nio.file.Files.deleteIfExists(dir);
        }
    }

    @Test
    void aPersonKnownOnlyLaterCountsFromWhenItIsKnown() throws Exception {
        Client c = start(options());
        String[] who = new String[1];
        Scope lazy = new Scope(() -> who[0]);
        People.State previous = c.people().enter(lazy);
        try {
            c.log("info", "before the login", null);
            who[0] = "u_late";
            c.log("info", "after the login", null);
            who[0] = "other";
            c.log("info", "the user does not change once known", null);
        } finally {
            c.people().leave(previous);
        }
        c.flush(3000);
        List<Map<String, Object>> logs = ingest.items("/v1/logs");
        assertNull(logs.get(0).get("user_id"));
        assertEquals("u_late", logs.get(1).get("user_id"));
        assertEquals("u_late", logs.get(2).get("user_id"));
    }

    @Test
    void theMessageBuiltFromAFieldWithASecretNameDoesNotLeakTheValue() throws Exception {
        Client c = start(options());
        c.fromLogger("info", "login u_1 with abc123xyz and card 4111111111111111", Map.of("senha", "abc123xyz", "cpf", "4111111111111111",
                "order", "u_1"), "app", System.currentTimeMillis(), null);
        c.log("info", "token tk-9 accepted", Map.of("token", "tk-9"));
        c.flush(3000);
        List<Map<String, Object>> logs = ingest.items("/v1/logs");
        assertEquals("login u_1 with [redacted] and card [redacted]", logs.get(0).get("message"));
        assertEquals("[redacted]", logs.get(0).get("senha"));
        assertEquals("token [redacted] accepted", logs.get(1).get("message"));
        assertEquals("a [redacted] b", Logs.hideSecretValues("a abcdef b", Map.of("password", "abcdef", "pass", "abc"),
                Redact.Policy.defaults()));
    }

    @Test
    void initIfNeededDoesNotWarnWhenTheAppAlreadyStarted() {
        // through the global client, without a key: it turns on (disabled, without a key) once and does not warn again
        FitaIntegration.initIfNeeded(new FitaOptions().enabled(false));
        assertFalse(FitaIntegration.initIfNeeded(new FitaOptions().enabled(false)));
        assertFalse(FitaIntegration.active());
    }
}
