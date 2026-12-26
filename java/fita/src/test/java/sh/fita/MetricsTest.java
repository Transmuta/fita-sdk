package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.ByteArrayOutputStream;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.atomic.AtomicBoolean;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.condition.EnabledOnOs;
import org.junit.jupiter.api.condition.OS;

/** Metrics through the whole client: what goes to {@code /v1/metrics}, when it goes, and what does not. */
class MetricsTest {
    static final String DURATION = "http.server.request.duration";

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
    }

    Client start(FitaOptions o, long intervalMs) {
        client = new Client(new PrintStream(err, true, StandardCharsets.UTF_8), env::get, intervalMs);
        client.init(o);
        return client;
    }

    Client start(FitaOptions o) {
        return start(o, Metrics.INTERVAL_MS);
    }

    FitaOptions options() {
        return new FitaOptions().key(ClientTest.KEY).host(ingest.url).julBridge(false).flushOnExit(false).captureUncaught(false).service("shop");
    }

    List<FakeIngest.Point> named(String name) throws Exception {
        List<FakeIngest.Point> out = new ArrayList<>();
        for (FakeIngest.Point p : ingest.points()) if (p.name.equals(name)) out.add(p);
        return out;
    }

    Set<String> names() throws Exception {
        Set<String> out = new HashSet<>();
        for (FakeIngest.Point p : ingest.points()) out.add(p.name);
        return out;
    }

    @Test
    void aThousandCallsBecomeOnePointWithTheSumInDelta() throws Exception {
        // only the app's metrics: a garbage collection during the test would add the process's own point
        Client c = start(options().release("2.14.1").metrics("app"));
        for (int i = 0; i < 1000; i++) c.metric("orders", 1, Map.of("gateway", "pix"), MetricType.COUNTER, null);
        assertTrue(c.flush(3000));
        assertEquals("Bearer " + ClientTest.KEY, ingest.at("/v1/metrics").get(0).headers.get("authorization"));
        List<FakeIngest.Point> points = ingest.points();
        assertEquals(1, points.size());
        FakeIngest.Point p = points.get(0);
        assertEquals("sum", p.kind);
        assertEquals(Map.of("gateway", "pix"), p.labels);
        assertEquals(1000.0, ((Number) p.data.get("asDouble")).doubleValue());
        assertEquals(1L, p.metric.get("aggregationTemporality"));
        assertEquals(true, p.metric.get("isMonotonic"));
        assertEquals("shop", p.resource.get("service.name"));
        assertEquals("production", p.resource.get("deployment.environment.name"));
        assertEquals("2.14.1", p.resource.get("service.version"));
        assertTrue(p.resource.containsKey("host.name"));
        long start = Long.parseLong((String) p.data.get("startTimeUnixNano"));
        long end = Long.parseLong((String) p.data.get("timeUnixNano"));
        assertTrue(start <= end && Math.abs(end / 1_000_000 - System.currentTimeMillis()) < 10_000);
    }

    @Test
    void itGoesByItselfAtTheIntervalAndTheNextPeriodStartsOver() throws Exception {
        Client c = start(options().metrics("app"), 60);
        c.metric("queue", 3, null, null, null);
        ingest.waitFor("/v1/metrics");
        c.metric("orders", 2, null, MetricType.COUNTER, null);
        ingest.waitFor("/v1/metrics", 2, 5000);
        List<FakeIngest.Point> points = ingest.points();
        assertEquals(List.of("queue", "orders"), List.of(points.get(0).name, points.get(1).name));
        assertEquals(2, points.size());
    }

    @Test
    void thePersonAndTheFlagAreNotLabelsAndThePasswordDoesNotLeave() throws Exception {
        Client c = start(options());
        c.withUser("u_4932", null, () -> {
            c.metric("logins", 1, Map.of("senha", "must-not-leak", "customer", "529.982.247-25"), null, null);
            return null;
        });
        c.flush(3000);
        assertEquals(Map.of("senha", "[redacted]", "customer", "[redacted]"), named("logins").get(0).labels);
        assertFalse(ingest.at("/v1/metrics").get(0).body.contains("must-not-leak"));
    }

    @Test
    void withTheFitaDownThePointWaitsInTheQueueAndArrivesLater() throws Exception {
        Client c = start(options().metrics("app"));
        ingest.status.put("/v1/metrics", 503);
        c.metric("queue", 3, null, null, null);
        assertFalse(c.flush(200));
        ingest.status.remove("/v1/metrics");
        assertTrue(c.flush(5000));
        assertEquals(3.0, ((Number) named("queue").get(named("queue").size() - 1).data.get("asDouble")).doubleValue());
    }

    @Test
    void itNeverThrowsAndWarnsWhatDidNotGo() throws Exception {
        new Client(new PrintStream(err, true, StandardCharsets.UTF_8), env::get).metric("queue", 1, null, null, null);
        Client c = start(options());
        c.metric("b", null, null, null, null);
        c.metric("c", Double.NaN, null, null, null);
        c.metric(null, 1, null, null, null);
        c.metric("hostile", 1, new java.util.AbstractMap<String, Object>() {
            @Override
            public Set<Entry<String, Object>> entrySet() {
                throw new IllegalStateException("crashed");
            }
        }, null, null);
        Map<String, Object> nulls = new HashMap<>();
        nulls.put(null, "x");
        nulls.put("ok", "y");
        c.metric("nulls", 1, nulls, null, null);
        c.flush(3000);
        assertTrue(err.toString(StandardCharsets.UTF_8).contains("\"b\" has no number"));
        assertFalse(names().contains("b") || names().contains("c"));
    }

    enum Gateway { PIX }

    @Test
    void aWholeNumberAndAnEnumAreLabelsLikeInTheOtherLanguages() throws Exception {
        Client c = start(options());
        c.metric("queue", 1, Map.of("n", 3.0, "g", Gateway.PIX, "c", 'x', "list", List.of(1)), null, null);
        c.flush(3000);
        assertEquals(Map.of("n", "3", "g", "PIX", "c", "x"), named("queue").get(0).labels);
    }

    @Test
    void theCutOfAValueNeverSplitsAnEmoji() throws Exception {
        Client c = start(options());
        c.metric("queue", 1, Map.of("x", "a".repeat(199) + "😀😀"), null, null);
        c.flush(3000);
        assertEquals("a".repeat(199), named("queue").get(0).labels.get("x"));
    }

    @Test
    void manyThreadsInTheSameSeriesLoseNothingEvenWhileThePeriodCloses() throws Exception {
        Metrics metrics = new Metrics(Redact.Policy.defaults(), (t, m) -> {});
        int threads = 16;
        int calls = 50_000;
        CountDownLatch go = new CountDownLatch(1);
        List<Thread> all = new ArrayList<>();
        for (int i = 0; i < threads; i++) {
            int id = i;
            Thread t = new Thread(() -> {
                try {
                    go.await();
                } catch (InterruptedException e) {
                    return;
                }
                for (int n = 0; n < calls; n++) {
                    metrics.record("orders", 1, Map.of("gateway", "pix"), MetricType.COUNTER, null);
                    metrics.record("time", 0.2, Map.of("route", "r" + (n + id) % 5), MetricType.HISTOGRAM, "s");
                }
            });
            t.start();
            all.add(t);
        }
        double sum = 0;
        long count = 0;
        double took = 0;
        AtomicBoolean done = new AtomicBoolean();
        go.countDown();
        while (true) {
            for (Metrics.Point p : metrics.drain()) {
                if (p.name.equals("orders")) sum += p.value;
                else {
                    count += p.count;
                    took += p.value;
                }
            }
            if (done.get()) break;
            boolean alive = false;
            for (Thread t : all) alive |= t.isAlive();
            if (!alive) done.set(true);
            else Thread.sleep(1);
        }
        assertEquals((double) threads * calls, sum);
        assertEquals((long) threads * calls, count);
        assertEquals(0.2 * threads * calls, took, 1e-3);
    }

    @Test
    void after24HoursTheKnownSeriesStartOver() {
        long[] now = {0};
        List<String> warned = new ArrayList<>();
        Metrics metrics = new Metrics(Redact.Policy.defaults(), (t, m) -> warned.add(t), new Metrics.Limits(10, 1, 10), () -> now[0]);
        metrics.record("m", 1, Map.of("u", "1"), null, null);
        metrics.drain();
        metrics.record("m", 1, Map.of("u", "2"), null, null);
        assertEquals(0, metrics.drain().size());
        assertEquals(List.of("metric:series:m"), warned);
        now[0] = Metrics.FORGET_MS;
        metrics.drain();
        metrics.record("m", 1, Map.of("u", "2"), null, null);
        assertEquals(1, metrics.drain().size());
    }

    @Test
    void offSendsNothingAndAppOnlyTheOnesOfTheApp() throws Exception {
        Client c = start(options().metrics(false));
        c.metric("queue", 1, null, null, null);
        c.request("GET", "/x", 200, 0.1);
        c.close(2000);
        assertEquals(0, ingest.at("/v1/metrics").size());

        env.put("FITA_METRICS", "app");
        c = start(options().metrics("all"));
        c.metric("queue", 1, null, null, null);
        c.request("GET", "/x", 200, 0.1);
        c.close(2000);
        assertEquals(Set.of("queue"), names());
    }

    @Test
    void thePublicKeyAndDevelopmentSendNothing() throws Exception {
        Client c = start(options().key("fita_br_pub_test1234567890"));
        c.metric("queue", 1, null, null, null);
        c.close(2000);
        c = start(options().env("development"));
        c.metric("queue", 1, null, null, null);
        c.close(2000);
        assertEquals(0, ingest.at("/v1/metrics").size());
        assertTrue(err.toString(StandardCharsets.UTF_8).contains(" metrics"));
    }

    @Test
    @EnabledOnOs(OS.LINUX)
    void theOnesOfTheProcessGoAtTheCloseWithTheNamesOfOpenTelemetry() throws Exception {
        Client c = start(options());
        System.gc();
        Thread.sleep(300); // the GC notification comes from another JVM thread
        c.close(3000);
        Map<String, String> units = Map.of("process.cpu.utilization", "1", "process.memory.usage", "By", "jvm.thread.count", "");
        for (Map.Entry<String, String> e : units.entrySet()) {
            List<FakeIngest.Point> found = named(e.getKey());
            assertEquals(1, found.size(), e.getKey() + " in " + ingest.points() + err.toString(StandardCharsets.UTF_8));
            assertEquals("gauge", found.get(0).kind);
            assertEquals(e.getValue(), found.get(0).unit);
            assertEquals(Map.of(), found.get(0).labels);
        }
        double cpu = ((Number) named("process.cpu.utilization").get(0).data.get("asDouble")).doubleValue();
        assertTrue(cpu >= 0 && cpu <= 1, "cpu " + cpu);
        assertTrue(((Number) named("process.memory.usage").get(0).data.get("asDouble")).doubleValue() > 10_000_000);
        assertTrue(((Number) named("jvm.thread.count").get(0).data.get("asDouble")).doubleValue() > 3);
        Set<String> types = new HashSet<>();
        for (FakeIngest.Point p : named("jvm.memory.used")) types.add(p.labels.get("jvm.memory.type"));
        assertEquals(Set.of("heap", "non_heap"), types);
        List<FakeIngest.Point> gc = named("jvm.gc.duration");
        assertFalse(gc.isEmpty(), "the collections");
        assertEquals("histogram", gc.get(0).kind);
        assertEquals("s", gc.get(0).unit);
        assertEquals(Set.of("jvm.gc.name"), gc.get(0).labels.keySet());
    }

    @Test
    void theFlushOfTheAppDoesNotSendTheOnesOfTheProcess() throws Exception {
        Client c = start(options());
        c.metric("queue", 1, null, null, null);
        c.flush(3000);
        Set<String> names = names();
        names.remove("jvm.gc.duration");
        assertEquals(Set.of("queue"), names);
    }

    @Test
    void inAFunctionNeitherTheProcessNorTheHostName() throws Exception {
        env.put("AWS_LAMBDA_FUNCTION_NAME", "charge");
        Client c = start(options());
        c.metric("queue", 1, null, null, null);
        c.close(3000);
        assertEquals(Set.of("queue"), names());
        assertFalse(ingest.points().get(0).resource.containsKey("host.name"));
    }

    @Test
    void theRequestsOfTheIntegrationsAreADistributionInSeconds() throws Exception {
        Client c = start(options());
        c.request("get", "/orders/{id}", 200, 0.03);
        c.request("GET", "/orders/{id}", 200, 0.05);
        c.request("GET", null, null, 1);
        c.flush(3000);
        List<FakeIngest.Point> points = named(DURATION);
        assertEquals(2, points.size());
        for (FakeIngest.Point p : points) {
            assertEquals("histogram", p.kind);
            assertEquals("s", p.unit);
            boolean route = p.labels.containsKey("http.route");
            assertEquals(route ? 2L : 1L, p.data.get("count"));
            assertEquals(15, ((List<?>) p.data.get("bucketCounts")).size());
            assertEquals(14, ((List<?>) p.data.get("explicitBounds")).size());
        }
    }
}
