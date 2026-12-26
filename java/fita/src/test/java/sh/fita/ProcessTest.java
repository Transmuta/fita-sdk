package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.BufferedReader;
import java.io.File;
import java.io.InputStreamReader;
import java.net.ServerSocket;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.condition.DisabledOnOs;
import org.junit.jupiter.api.condition.OS;
import org.junit.jupiter.api.io.TempDir;

/** The process of a real app, in a child JVM: how it ends, with and without the SDK. */
@SuppressWarnings("unchecked")
class ProcessTest {
    FakeIngest ingest;

    @TempDir
    Path dir;

    @BeforeEach
    void setUp() throws Exception {
        ingest = new FakeIngest();
    }

    @AfterEach
    void tearDown() {
        ingest.close();
    }

    static final class Run {
        int code;
        String stderr;
        long millis;
    }

    Process spawn(String mode, String host) throws Exception {
        String java = System.getProperty("java.home") + File.separator + "bin" + File.separator + "java";
        List<String> command = new ArrayList<>(List.of(java, "-cp", System.getProperty("fita.testClasspath"), "sh.fita.fixture.App", mode));
        String agent = System.getProperty("fita.testAgent"); // the coverage one, when it is on
        if (agent != null) command.add(1, agent);
        ProcessBuilder pb = new ProcessBuilder(command);
        Map<String, String> env = pb.environment();
        env.keySet().removeIf(k -> k.startsWith("FITA_"));
        env.put("FITA_KEY", ClientTest.KEY);
        env.put("FITA_RELEASE", "v1");
        env.put("FITA_HOST", host);
        env.put("FITA_SERVICE", "process");
        pb.redirectError(dir.resolve(mode + ".err").toFile());
        return pb.start();
    }

    Run run(String mode, String host) throws Exception {
        long t = System.nanoTime();
        Process p = spawn(mode, host);
        assertTrue(p.waitFor(30, TimeUnit.SECONDS), "the process did not end");
        Run r = new Run();
        r.code = p.exitValue();
        r.millis = (System.nanoTime() - t) / 1_000_000;
        r.stderr = new String(Files.readAllBytes(dir.resolve(mode + ".err")), StandardCharsets.UTF_8);
        return r;
    }

    Map<String, Object> event() throws Exception {
        String body = ingest.waitFor("/api/1/envelope/").get(0).body;
        return (Map<String, Object>) Json.parse(body.split("\n")[2], 32);
    }

    static List<Map<String, Object>> values(Map<String, Object> event) {
        return (List<Map<String, Object>>) ((Map<String, Object>) event.get("exception")).get("values");
    }

    @Test
    void unhandledErrorIsSentWrittenToStderrAndExitsWith1() throws Exception {
        Run r = run("crash", ingest.url);
        assertEquals(1, r.code, r.stderr);
        assertTrue(r.stderr.contains("Exception in thread \"main\" java.lang.IllegalStateException: unhandled crash"), r.stderr);
        assertTrue(r.stderr.contains("\tat sh.fita.fixture.App.main"), r.stderr);
        Map<String, Object> last = values(event()).get(0);
        assertEquals("unhandled crash", last.get("value"));
        assertEquals(Map.of("type", "UncaughtExceptionHandler", "handled", false), last.get("mechanism"));
        assertEquals(1, ingest.items("/v1/logs").size());
    }

    @Test
    void anErrorInAThreadIsSentAndTheProcessGoesOn() throws Exception {
        Run r = run("thread-crash", ingest.url);
        assertEquals(0, r.code, r.stderr);
        assertTrue(r.stderr.contains("Exception in thread \"worker\""), r.stderr);
        assertEquals("crashed in the thread", values(event()).get(0).get("value"));
        assertEquals("the process carried on", ingest.items("/v1/logs").get(0).get("message"));
    }

    @Test
    void theAppThatHandlesItsOwnErrorDecides() throws Exception {
        Run r = run("app-handler", ingest.url);
        assertEquals(3, r.code, r.stderr);
        assertTrue(r.stderr.contains("the app handled: handled by the app"), r.stderr);
    }

    @Test
    void theNormalEndSendsWhatIsInTheQueueAndTheThreadsDoNotHoldTheProcess() throws Exception {
        Run r = run("exit", ingest.url);
        assertEquals(0, r.code, r.stderr);
        assertEquals("at the end of main", ingest.items("/v1/logs").get(0).get("message"));
        List<String> metrics = new ArrayList<>();
        for (FakeIngest.Point p : ingest.points()) metrics.add(p.name);
        assertTrue(metrics.contains("orders") && metrics.contains("jvm.thread.count"), metrics.toString());
        assertTrue(r.millis < 10_000, "it took " + r.millis + " ms");
        assertFalse(r.stderr.contains("[fita]"), r.stderr);
    }

    @Test
    void everyPublicCallArrivesFromAnAppThatUsesTheWholeApi() throws Exception {
        ingest.rules = List.of(ClientTest.toggle("new-flow", List.of(ClientTest.EVERYONE), true));
        Process p = spawn("api", ingest.url);
        String out = new String(p.getInputStream().readAllBytes(), StandardCharsets.UTF_8).trim();
        assertTrue(p.waitFor(30, TimeUnit.SECONDS));
        String stderr = new String(Files.readAllBytes(dir.resolve("api.err")), StandardCharsets.UTF_8);
        assertEquals("true true on true true 32 32", out, stderr);
        assertEquals("", stderr);
        List<String> logs = new ArrayList<>();
        for (Map<String, Object> l : ingest.items("/v1/logs")) {
            logs.add(l.get("level") + " " + l.get("message") + " " + l.get("order") + " " + l.get("user_id"));
        }
        assertEquals(List.of("debug d1 null null", "debug d2 7 null", "info i1 null null", "info i2 7 null", "warn w1 null null",
                "warn w2 7 null", "error e1 null null", "error e2 7 null", "info with the user null u_3"), logs);
        // several go at once, and arrive in any order
        assertEquals(Set.of(Map.of(), Map.of("order", 7L)),
                Set.of(ingest.errors().get(0).get("extra"), ingest.errors().get(1).get("extra")));
        List<Object> events = new ArrayList<>();
        for (Map<String, Object> e : ingest.items("/v1/events")) events.add(e.get("type") + " " + e.get("name"));
        assertEquals(List.of("identify null", "identify null", "event viewed", "event purchased", "exposure null"), events);
        List<String> points = new ArrayList<>();
        for (FakeIngest.Point m : ingest.points()) points.add(m.kind + " " + m + " " + m.unit);
        java.util.Collections.sort(points);
        assertEquals(List.of("gauge queue{shop=center} ", "gauge queue{} ", "histogram duration{shop=center} s", "sum orders{shop=center} "), points);
    }

    @Test
    void withTheFitaMuteTheFlushAndTheEndWait2SecondsInAll() throws Exception {
        ingest.delayMs = 30_000;
        Process p = spawn("flush-exit", ingest.url);
        // when flush returned, after waiting its 2 s
        long flushed = Long.parseLong(new String(p.getInputStream().readAllBytes(), StandardCharsets.UTF_8).trim());
        assertTrue(p.waitFor(30, TimeUnit.SECONDS));
        long end = System.currentTimeMillis() - flushed;
        assertEquals(0, p.exitValue());
        assertTrue(end < 1500, "the end waited longer by " + end + " ms");
    }

    @Test
    void systemExitKeepsItsCodeAndSendsFirst() throws Exception {
        Run r = run("system-exit", ingest.url);
        assertEquals(7, r.code, r.stderr);
        assertEquals("before the exit", ingest.items("/v1/logs").get(0).get("message"));
    }

    @Test
    void withTheFitaDownTheEndWaitsAtMost2Seconds() throws Exception {
        int port;
        try (ServerSocket s = new ServerSocket(0)) {
            port = s.getLocalPort();
        }
        // the JVM alone takes a few tenths of a second to start; the SDK waits up to 2 s
        Run base = run("exit", "http://127.0.0.1:" + port);
        assertEquals(0, base.code, base.stderr);
        assertTrue(base.millis < 2000 + 3000, "it took " + base.millis + " ms");
        Run crash = run("crash", "http://127.0.0.1:" + port);
        assertEquals(1, crash.code);
        assertTrue(crash.millis < 2000 + 3000, "it took " + crash.millis + " ms");
    }

    @Test
    @DisabledOnOs(OS.WINDOWS)
    void sigtermSendsWhatIsMissingAndEndsByTheSignal() throws Exception {
        Process p = spawn("sigterm", ingest.url);
        BufferedReader out = new BufferedReader(new InputStreamReader(p.getInputStream(), StandardCharsets.UTF_8));
        assertEquals("ready", out.readLine());
        p.destroy(); // SIGTERM
        assertTrue(p.waitFor(10, TimeUnit.SECONDS));
        assertEquals(143, p.exitValue());
        List<Object> msgs = new ArrayList<>();
        for (Map<String, Object> m : ingest.items("/v1/logs")) msgs.add(m.get("message"));
        assertEquals(List.of("before the signal"), msgs);
    }
}
