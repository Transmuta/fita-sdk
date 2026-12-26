package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.regex.Pattern;
import org.junit.jupiter.api.Test;

/** The options of the server SDK, by the code and by the environment, and what each wrong value says. */
@SuppressWarnings("unchecked")
class OptionsTest extends WithClient {
    @Test
    void eachWrongValueSaysSoAndTheDefaultStands() throws Exception {
        start(options().logLevel("loud").burst(-1, Duration.ofSeconds(1)).flagsInterval(Duration.ofMillis(10)).ignoreErrors((String) null)
                .tracePropagationTargets((String) null).batch(new BatchOptions().maxItems(0).interval(Duration.ofHours(1))));
        String said = warnings();
        for (String expected : new String[] {"the log level loud does not exist", "burst needs a maximum from 0 up", "flagsInterval goes from 1 s to 1 h: using 1 s",
            "ignoreErrors takes texts and expressions", "tracePropagationTargets takes hosts", "the maximum items go from 1 to 500", "the interval goes from 0.1 s to 60 s"}) {
            assertTrue(said.contains(expected), expected + " in " + said);
        }
    }

    @Test
    void theEnvironmentTurnsTheRoutineAndTheStaticFilesOnAndOff() throws Exception {
        Client c = start(options().ignorePaths("/ping"));
        assertTrue(c.isRoutine("GET", "/healthz") && c.isRoutine("GET", "/ping/x") && c.isRoutine("GET", "/app.js"));
        assertFalse(c.isRoutine("GET", "/orders") || c.isRoutine("GET", null));
        c.close(100);
        env.put("FITA_IGNORE_PATHS", "/saude, /interno");
        env.put("FITA_IGNORE_STATIC_ASSETS", "off");
        c = start(options().ignorePaths("/ping"));
        assertTrue(c.isRoutine("GET", "/saude") && c.isRoutine("GET", "/ping") && c.isRoutine("GET", "/health"));
        assertFalse(c.isRoutine("GET", "/app.js"));
        c.close(100);
        env.put("FITA_TRACE_ROUTINE", "yes");
        c = start(options());
        assertFalse(c.isRoutine("GET", "/healthz"));
        c.close(100);
        env.put("FITA_TRACE_ROUTINE", "0");
        env.remove("FITA_IGNORE_STATIC_ASSETS");
        c = start(options().traceRoutine(true).ignoreStaticAssets(false));
        assertTrue(c.isRoutine("GET", "/healthz"));
        assertFalse(c.isRoutine("GET", "/app.js"));
        assertFalse(c.isTarget("https://api.example.com/"));
        c.close(100);
        c = start(options().tracePropagationTargets("api.example.com").tracePropagationTargets(Pattern.compile("^http://10\\.")));
        assertTrue(c.isTarget("https://api.example.com/x") && c.isTarget("http://10.0.0.1/"));
        assertFalse(new Client(null, env::get).isTarget("http://10.0.0.1/"));
    }

    @Test
    void theBurstCapDropsTheExtraAndSaysHowMany() throws Exception {
        Client c = start(options().burst(2, Duration.ofMinutes(1)));
        for (int i = 0; i < 5; i++) c.log("info", "loop " + i, null);
        c.log("error", "it broke", null);
        c.flush(3000);
        List<Object> messages = new ArrayList<>();
        for (Map<String, Object> l : ingest.items("/v1/logs")) messages.add(l.get("message"));
        assertEquals(List.of("loop 0", "loop 1", "it broke", "fita: 3 logs dropped by the burst cap"), messages);
        Map<String, Object> said = ingest.items("/v1/logs").get(3);
        assertEquals(3L, said.get("fita.dropped"));
        assertEquals("warn", said.get("level"));
        assertEquals("checkout", said.get("service"));
        assertTrue(warnings().contains("3 logs dropped by the burst cap"));
        c.close(1000);
        Client off = start(options().burst(false));
        for (int i = 0; i < Burst.MAX + 5; i++) off.log("info", "x", null);
        off.flush(5000);
        assertEquals(Burst.MAX + 5 + 4, ingest.items("/v1/logs").size());
    }

    @Test
    void theIgnoredErrorsDoNotGoAndDoNotCountAsSent() throws Exception {
        Client c = start(options().ignoreErrors("ClientAbort", "java.lang.ArithmeticException: ").ignoreErrors(Pattern.compile("^Timeout after \\d+")));
        IllegalStateException aborted = new IllegalStateException("ClientAbortException");
        assertNull(c.captureError(aborted, null));
        assertNull(c.captureUnhandled(new IllegalStateException("Timeout after 30 ms"), "spring", null));
        assertNull(c.captureError(new ArithmeticException("/ by zero"), null));
        assertNotNull(c.captureUnhandled(new RuntimeException("wrapper", aborted), "spring", null), "only the error itself is compared");
        c.flush(3000);
        assertEquals(1, ingest.errors().size());
    }

    @Test
    void usingItBeforeInitSaysSoOnceAndTurnedOffSaysNothing() {
        err.reset();
        client = new Client(new java.io.PrintStream(err, true), env::get);
        client.log("info", "x", null);
        client.captureError(new IllegalStateException(), null);
        client.flag("x", true);
        assertEquals(1, warnings().split("before Fita.init", -1).length - 1, warnings());
        assertTrue(warnings().contains("Fita.info was used before Fita.init"));
        err.reset();
        env.put("FITA_ENABLED", "false");
        Client off = new Client(new java.io.PrintStream(err, true), env::get);
        off.track("x", null);
        off.metric("x", 1, null, null, null);
        off.heartbeat("x", HeartbeatStatus.OK, null);
        assertEquals("on", off.variant("x", "on"));
        assertEquals(Map.of(), off.flags(false));
        assertEquals("", warnings());
    }

    @Test
    void withoutAReleaseItWarnsAndInDevelopmentItDoesNot() throws Exception {
        start(options().release(null)).close(100);
        assertTrue(warnings().contains("no release: set FITA_RELEASE"));
        err.reset();
        env.put("FITA_ENV", "development");
        start(options().release(null));
        assertFalse(warnings().contains("no release"), warnings());
    }

    @Test
    void aJsonLineOfTheAppsLoggerBecomesTheLogItDescribes() throws Exception {
        Client c = start(options());
        c.fromLogger("info", "{\"level\":\"warning\",\"msg\":\"paid\",\"order\":7,\"password\":\"x\"}", Map.of("order", 8), "app", 0, null);
        c.fromLogger("info", "{\"level\":\"debug\",\"msg\":\"noise\"}", null, "app", 0, null);
        c.fromLogger("debug", "{\"level\":\"error\",\"msg\":\"loud\"}", null, "app", 0, null);
        c.flush(3000);
        List<Map<String, Object>> logs = ingest.items("/v1/logs");
        assertEquals(2, logs.size());
        assertEquals("paid", logs.get(0).get("message"));
        assertEquals("warn", logs.get(0).get("level"));
        assertEquals(8L, logs.get(0).get("order"), "the field that came apart wins");
        assertEquals("[redacted]", logs.get(0).get("password"));
        assertEquals("loud", logs.get(1).get("message"));
    }

    @Test
    void theFlagsForThePageAreOnlyTheOnesMarked() throws Exception {
        Map<String, Object> open = toggle("open", List.of(EVERYONE), true);
        open.put("client_side", true);
        Map<String, Object> server = toggle("server", List.of(EVERYONE), true);
        server.put("client_side", false);
        ingest.rules = List.of(open, server);
        Client c = start(options());
        assertTrue(c.ready(5000));
        Map<String, String> on = Map.of("variant", "on", "value", "true");
        c.withUser("u_1", null, () -> {
            assertEquals(Map.of("open", on, "server", on), c.flags(false));
            assertEquals(Map.of("open", on), c.flags(true));
            return null;
        });
        c.flush(2000);
        assertEquals(List.of(), ingest.items("/v1/events"), "it is not an exposure");
        c.close(100);
        ingest.etag = "\"v2\"";
        ingest.rules = List.of(toggle("open", List.of(EVERYONE), true));
        Client older = start(options());
        assertTrue(older.ready(5000));
        assertEquals(Map.of(), older.flags(true));
        assertTrue(warnings().contains("does not say which flags the browser may see"));
    }

    @Test
    void theJsonForThePageCannotCloseTheTag() throws Exception {
        String json = Fita.toHtmlJson(Map.of("a", "</script><!-- & \u2028\u2029"));
        assertFalse(json.contains("<") || json.contains(">") || json.contains("&") || json.contains("\u2028"));
        assertEquals(Map.of("a", "</script><!-- & \u2028\u2029"), Json.parse(json, 8));
        List<Object> loop = new ArrayList<>();
        loop.add(loop);
        assertEquals("null", Fita.toHtmlJson(loop));
        assertEquals("null", Fita.toHtmlJson(null));
    }

    @Test
    void aNewerShapeOfTheRulesKeepsTheLastOnes() throws Exception {
        ingest.rules = List.of(toggle("a", List.of(EVERYONE), true));
        Client c = start(options().flagsInterval(Duration.ofSeconds(1)));
        assertTrue(c.ready(5000));
        ingest.status.put("/v1/flags/rules", 200);
        ingest.forced = "{\"schema\":2,\"flags\":[]}";
        int before = ingest.at("/v1/flags/rules").size();
        ingest.waitFor("/v1/flags/rules", before + 2, 6000);
        assertTrue(c.flag("a", false));
        assertTrue(warnings().contains("newer shape than this SDK knows"));
    }

    @Test
    void theExposureGoesOncePerVariantAndOnlyWhenItIsFinal() throws Exception {
        Map<String, Object> cohort = Map.of("who", Map.of("kind", "cohort", "cohort", "vips"), "percent", 100L, "split", Map.of("on", 100L));
        ingest.rules = List.of(toggle("vip", List.of(cohort), true));
        ingest.cohortBody = "{\"flags\":{\"vip\":{\"variant\":\"on\",\"value\":\"true\"}}}";
        Client c = start(options());
        assertTrue(c.ready(5000));
        c.withUser("u_1", Map.of("properties", Map.of("plan", "pro")), () -> {
            c.flag("vip", false); // Fita has not answered: this variant may change
            long until = System.currentTimeMillis() + 5000;
            while (!c.flag("vip", false) && System.currentTimeMillis() < until) Thread.onSpinWait();
            c.flag("vip", false);
            return null;
        });
        c.withUser("u_1", Map.of("properties", Map.of("plan", "free")), () -> c.flag("vip", false));
        c.flush(3000);
        ingest.waitFor("/v1/flags", 2, 3000); // another plan is another question
        List<Map<String, Object>> events = ingest.items("/v1/events");
        assertEquals(1, events.size(), events.toString());
        assertTrue(events.get(0).toString().contains("on"), events.toString());
    }

    @Test
    void theErrorsGoTogetherAndAfterAFailureOneTriesAgain() throws Exception {
        ingest.status.put("/api/1/envelope/", 503);
        ingest.delayMs = 400; // the first answer comes after all twenty left, even on a busy machine
        Client c = start(options());
        for (int i = 0; i < 40; i++) c.captureError(new IllegalStateException("e" + i), null);
        ingest.waitFor("/api/1/envelope/", 20, 3000);
        Thread.sleep(600);
        assertEquals(20, ingest.at("/api/1/envelope/").size(), "they failed together: that is one failure, and the wait is one");
        Thread.sleep(1200);
        assertEquals(21, ingest.at("/api/1/envelope/").size(), "one alone tries again");
        ingest.status.clear();
        assertTrue(c.flush(5000));
        assertEquals(61, ingest.at("/api/1/envelope/").size());
    }
}
