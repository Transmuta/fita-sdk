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
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.BiConsumer;
import java.util.function.Consumer;
import java.util.function.Function;
import java.util.function.Supplier;
import java.util.logging.Level;
import java.util.logging.Logger;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

/** The client, against a fake ingest on the machine itself. */
@SuppressWarnings("unchecked")
class ClientTest {
    static final String KEY = "fita_br_sec_test1234567890";
    static final Map<String, Object> EVERYONE = Map.of("who", Map.of("kind", "everyone"), "percent", 100L, "split", Map.of("on", 100L));

    FakeIngest ingest;
    ByteArrayOutputStream err;
    Map<String, String> env;
    Client client;

    static Map<String, Object> toggle(String key, List<Object> rules, boolean on) {
        Map<String, Object> f = new LinkedHashMap<>();
        f.put("key", key);
        f.put("kind", "toggle");
        f.put("variants", List.of(Map.of("key", "off", "value", "false"), Map.of("key", "on", "value", "true")));
        f.put("fallback", "off");
        f.put("on", on);
        f.put("rules", rules);
        f.put("rest", "off");
        return f;
    }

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
        return new FitaOptions().key(KEY).host(ingest.url).julBridge(false).flushOnExit(false).captureUncaught(false).service("checkout");
    }

    String warnings() {
        return err.toString(StandardCharsets.UTF_8);
    }

    @Test
    void logsGoInBatchesWithTheKeyInTheHeaderAndNeverInTheAddress() throws Exception {
        Client c = start(options());
        c.log("info", "first", Map.of("order", 1));
        c.log("warn", "second", null);
        assertTrue(c.flush(3000));
        List<FakeIngest.Received> sent = ingest.waitFor("/v1/logs");
        assertEquals(1, sent.size());
        FakeIngest.Received r = sent.get(0);
        assertEquals("Bearer " + KEY, r.headers.get("authorization"));
        assertEquals("fita-sh-java/" + Version.VALUE, r.headers.get("user-agent"));
        assertEquals("", r.query);
        List<Map<String, Object>> items = ingest.items("/v1/logs");
        assertEquals(2, items.size());
        Map<String, Object> first = items.get(0);
        assertEquals("first", first.get("message"));
        assertEquals("info", first.get("level"));
        assertEquals("checkout", first.get("service"));
        assertEquals("production", first.get("env"));
        assertEquals(1L, first.get("order"));
        assertTrue(((String) first.get("dt")).matches("\\d{4}-\\d\\d-\\d\\dT\\d\\d:\\d\\d:\\d\\d\\.\\d{3}Z"));
    }

    @Test
    void passwordAndCpfDoNotLeaveEvenIfBeforeSendPutsThemBack() throws Exception {
        Client c = start(options().beforeSend(item -> {
            ((Map<String, Object>) item.get("data")).put("senha", "came back");
            return item;
        }));
        c.log("info", "cpf 529.982.247-25", Map.of("cpf", "529.982.247-25", "password", "x", "nested", Map.of("token", "t")));
        c.flush(3000);
        Map<String, Object> log = ingest.items("/v1/logs").get(0);
        assertEquals("cpf [redacted]", log.get("message"));
        assertEquals("[redacted]", log.get("cpf"));
        assertEquals("[redacted]", log.get("password"));
        assertEquals("[redacted]", log.get("senha"));
        assertEquals(Map.of("token", "[redacted]"), log.get("nested"));
        assertFalse(ingest.at("/v1/logs").get(0).body.contains("came back"));
    }

    @Test
    void aBrokenEmojiDoesNotTakeTheRestOfTheBatchWithIt() throws Exception {
        String half = "hi \ud83d";
        Client c = start(options().service("shop \ud83d").metrics("app"));
        c.log("info", "good", null);
        c.log("info", half, Map.of(half, half));
        c.track("purchased", Map.of("order", 1));
        c.track("a".repeat(199) + "😀", Map.of(half, half));
        c.captureError(new IllegalStateException(half), Map.of(half, half));
        c.metric("queue " + half, 1, Map.of(half, half), null, null);
        assertTrue(c.flush(3000));
        for (FakeIngest.Received r : ingest.received) {
            for (int i = 0; i < r.body.length(); i++) {
                assertFalse(r.body.startsWith("\\ud", i), "escaped half in " + r.path + ": " + r.body);
            }
        }
        List<Map<String, Object>> logs = ingest.items("/v1/logs");
        assertEquals(List.of("good", "hi \ufffd"), List.of(logs.get(0).get("message"), logs.get(1).get("message")));
        assertEquals("hi \ufffd", logs.get(1).get("hi \ufffd"));
        assertEquals("shop \ufffd", logs.get(0).get("service"));
        assertEquals("a".repeat(199), ingest.items("/v1/events").get(1).get("name"));
        List<Map<String, Object>> values = (List<Map<String, Object>>) ((Map<String, Object>) ingest.errors().get(0).get("exception")).get("values");
        assertEquals("hi \ufffd", values.get(0).get("value"));
        assertEquals("queue hi \ufffd", ingest.points().get(0).name);
        assertEquals(Map.of("hi \ufffd", "hi \ufffd"), ingest.points().get(0).labels);
    }

    @Test
    void beforeSendCanDropAndChange() throws Exception {
        Client c = start(options().beforeSend(item -> {
            Map<String, Object> data = (Map<String, Object>) item.get("data");
            if ("outside".equals(data.get("message"))) return null;
            data.put("extra", "yes");
            return item;
        }));
        c.log("info", "outside", null);
        c.log("info", "inside", null);
        c.flush(3000);
        List<Map<String, Object>> items = ingest.items("/v1/logs");
        assertEquals(1, items.size());
        assertEquals("yes", items.get(0).get("extra"));
    }

    @Test
    void theRedactOptionAllowsAnExactNameAndWarnsWhenItTriesAPassword() throws Exception {
        Client c = start(options().redact(new RedactOptions().allow("card_brand", "password").fields("resume")));
        c.log("info", "x", Map.of("card_brand", "visa", "password", "p", "resume", 7));
        c.flush(3000);
        Map<String, Object> log = ingest.items("/v1/logs").get(0);
        assertEquals("visa", log.get("card_brand"));
        assertEquals("[redacted]", log.get("password"));
        assertEquals("[redacted]", log.get("resume"));
        assertTrue(warnings().contains("does not release password"));
    }

    @Test
    void belowTheMinimumLevelDoesNotLeaveAndOutsideProductionTheDefaultIsDebug() throws Exception {
        Client c = start(options().logLevel("warn"));
        c.log("info", "no", null);
        c.log("error", "yes", null);
        c.flush(3000);
        assertEquals(List.of("yes"), messages());
        c.close(500);
        client = null;
        FakeIngest other = ingest;
        ingest = new FakeIngest();
        other.close();
        Client d = start(options().env("staging"));
        d.log("debug", "deep", null);
        d.flush(3000);
        assertEquals(List.of("deep"), messages());
    }

    List<Object> messages() throws Exception {
        List<Object> out = new ArrayList<>();
        for (Map<String, Object> m : ingest.items("/v1/logs")) out.add(m.get("message"));
        return out;
    }

    @Test
    void whatTheAppWritesWithJulAlsoGoesWithItsLevelAndTheError() throws Exception {
        Client c = start(options().julBridge(true));
        Logger app = Logger.getLogger("shop.checkout");
        Level before = app.getLevel();
        try {
            app.info("order {0} confirmed");
            app.log(Level.INFO, "order {0} paid", "88231");
            app.log(Level.SEVERE, "crashed", new IllegalStateException("insufficient funds"));
            app.fine("too fine"); // the JUL level (INFO) does not let it through
            Logger.getLogger("sh.fita.anything").warning("from the SDK itself, does not come back");
            c.flush(3000);
        } finally {
            app.setLevel(before);
        }
        List<Map<String, Object>> items = ingest.items("/v1/logs");
        List<Object> msgs = new ArrayList<>();
        for (Map<String, Object> m : items) msgs.add(m.get("message"));
        assertEquals(List.of("order {0} confirmed", "order 88231 paid", "crashed"), msgs);
        assertEquals("shop.checkout", items.get(0).get("logger"));
        assertEquals("error", items.get(2).get("level"));
        Map<String, Object> error = (Map<String, Object>) items.get(2).get("error");
        assertEquals("IllegalStateException", error.get("name"));
        assertTrue(((String) error.get("stack")).contains("\tat sh.fita.ClientTest"));
        c.close(500);
        client = null;
        int handlers = Logger.getLogger("").getHandlers().length;
        app.info("after close");
        assertEquals(handlers, Logger.getLogger("").getHandlers().length);
    }

    @Test
    void errorsGoInTheSentryEnvelopeWithTheChainAndThePerson() throws Exception {
        Client c = start(options().release("abc123"));
        String[] id = new String[1];
        c.withUser("u_1", () -> {
            id[0] = c.captureError(new IllegalStateException("gateway down", new RuntimeException("database timeout")),
                    Map.of("order", 88231, "senha", "x"));
            return null;
        });
        assertTrue(id[0].matches("[0-9a-f]{32}"));
        c.flush(3000);
        FakeIngest.Received r = ingest.waitFor("/api/1/envelope/").get(0);
        assertNull(r.headers.get("authorization"));
        assertEquals("Sentry sentry_version=7, sentry_key=" + KEY + ", sentry_client=fita-sh-java/" + Version.VALUE,
                r.headers.get("x-sentry-auth"));
        assertEquals("application/x-sentry-envelope", r.headers.get("content-type"));
        String[] lines = r.body.split("\n", -1);
        assertEquals(4, lines.length);
        Map<String, Object> header = (Map<String, Object>) Json.parse(lines[0], 8);
        assertEquals(id[0], header.get("event_id"));
        Map<String, Object> item = (Map<String, Object>) Json.parse(lines[1], 8);
        assertEquals((long) lines[2].getBytes(StandardCharsets.UTF_8).length, item.get("length"));
        Map<String, Object> event = (Map<String, Object>) Json.parse(lines[2], 32);
        assertEquals(id[0], event.get("event_id"));
        assertEquals("java", event.get("platform"));
        assertEquals("production", event.get("environment"));
        assertEquals("abc123", event.get("release"));
        assertEquals(Map.of("id", "u_1"), event.get("user"));
        assertEquals("[redacted]", ((Map<String, Object>) event.get("extra")).get("senha"));
        List<Map<String, Object>> values = (List<Map<String, Object>>) ((Map<String, Object>) event.get("exception")).get("values");
        assertEquals("database timeout", values.get(0).get("value"));
        assertEquals("gateway down", values.get(1).get("value"));
        assertEquals("IllegalStateException", values.get(1).get("type"));
        assertEquals("java.lang", values.get(1).get("module"));
        assertEquals(Map.of("type", "generic", "handled", true), values.get(1).get("mechanism"));
        List<Map<String, Object>> frames = (List<Map<String, Object>>) ((Map<String, Object>) values.get(1).get("stacktrace")).get("frames");
        Map<String, Object> last = frames.get(frames.size() - 1);
        assertEquals("sh.fita.ClientTest", ((String) last.get("module")).replaceAll("\\$.*", ""));
        assertEquals("ClientTest.java", last.get("filename"));
        assertTrue(last.containsKey("lineno"));
        assertEquals(Map.of("service", "checkout"), event.get("tags"));
    }

    @Test
    void flagsAnswerRightAwayFallbackUntilTheRulesArriveThenTheRule() throws Exception {
        ingest.rules = List.of(toggle("new-flow", List.of(EVERYONE), true));
        ingest.delayMs = 300;
        Client c = start(options());
        assertFalse(c.flag("new-flow", false));
        assertTrue(c.ready(5000));
        assertTrue(c.flag("new-flow", false));
        assertTrue(c.flag("another", true));
        assertEquals("x", c.variant("another", "x"));
    }

    @Test
    void offFlagGivesItsFallbackAndVariantAndConfigComeRight() throws Exception {
        Map<String, Object> variants = new LinkedHashMap<>();
        variants.put("key", "color");
        variants.put("kind", "variants");
        variants.put("variants", List.of(Map.of("key", "blue", "value", "blue"), Map.of("key", "green", "value", "green")));
        variants.put("fallback", "blue");
        variants.put("on", true);
        variants.put("rules", List.of(Map.of("who", Map.of("kind", "everyone"), "percent", 100L, "split", Map.of("green", 100L))));
        variants.put("rest", "blue");
        Map<String, Object> config = new LinkedHashMap<>(variants);
        config.put("key", "limit");
        config.put("kind", "config");
        config.put("variants", List.of(Map.of("key", "low", "value", "10"), Map.of("key", "high", "value", "500")));
        config.put("fallback", "low");
        config.put("rules", List.of(Map.of("who", Map.of("kind", "everyone"), "percent", 100L, "split", Map.of("high", 100L))));
        config.put("rest", "low");
        ingest.rules = List.of(toggle("turned-off", List.of(EVERYONE), false), variants, config);
        Client c = start(options());
        assertTrue(c.ready(5000));
        assertFalse(c.flag("turned-off", true));
        assertEquals("green", c.variant("color", "x"));
        assertEquals("500", c.variant("limit", "1"));
    }

    @Test
    void insideWithUserTheVariantGoesInLogsErrorsAndExposureLeavesOncePerPerson() throws Exception {
        ingest.rules = List.of(toggle("new-flow", List.of(EVERYONE), true));
        Client c = start(options());
        assertTrue(c.ready(5000));
        for (int i = 0; i < 3; i++) {
            c.withUser("u_9", () -> {
                c.flag("new-flow", false);
                c.log("info", "inside", null);
                c.captureError(new RuntimeException("x"), null);
                return null;
            });
        }
        c.log("info", "outside", null);
        c.flush(3000);
        List<Map<String, Object>> logs = ingest.items("/v1/logs");
        assertEquals("u_9", logs.get(0).get("user_id"));
        assertEquals("on", logs.get(0).get("flag.new-flow"));
        assertNull(logs.get(3).get("user_id"));
        assertNull(logs.get(3).get("flag.new-flow"));
        List<Map<String, Object>> exposures = new ArrayList<>();
        for (Map<String, Object> e : ingest.items("/v1/events")) if ("exposure".equals(e.get("type"))) exposures.add(e);
        assertEquals(1, exposures.size());
        assertEquals("on", exposures.get(0).get("variant"));
        assertEquals("u_9", exposures.get(0).get("person_id"));
        assertEquals("server", exposures.get(0).get("session_id"));
        String body = ingest.at("/api/1/envelope/").get(0).body;
        Map<String, Object> event = (Map<String, Object>) Json.parse(body.split("\n")[2], 32);
        assertEquals("on", ((Map<String, Object>) event.get("tags")).get("flag.new-flow"));
    }

    @Test
    void withUserRestoresThePreviousPersonAndLetsTheAppErrorPass() {
        Client c = start(options());
        RuntimeException boom = new RuntimeException("from the app");
        RuntimeException got = assertThrows(RuntimeException.class, () -> c.withUser("u_1", () -> {
            throw boom;
        }));
        assertEquals(boom, got);
        assertEquals("u_2", c.withUser("u_1", () -> c.withUser("u_2", () -> "u_2")));
        assertEquals("ok", c.withUser(null, () -> "ok"));
    }

    @Test
    void unchangedRulesComeBackAs304ByTheEtag() throws Exception {
        ingest.rules = List.of(toggle("new-flow", List.of(EVERYONE), true));
        start(options().flagsInterval(Duration.ofMillis(100)));
        List<FakeIngest.Received> got = ingest.waitFor("/v1/flags/rules", 2, 5000);
        assertNull(got.get(0).headers.get("if-none-match"));
        assertEquals("\"v1\"", got.get(1).headers.get("if-none-match"));
        assertEquals("env=production", got.get(0).query);
        assertEquals("Bearer " + KEY, got.get(0).headers.get("authorization"));
    }

    @Test
    void readyGivesUpOnTimeWhenTheFitaDoesNotAnswer() {
        ingest.status.put("/v1/flags/rules", 503);
        Client c = start(options());
        long t = System.nanoTime();
        assertFalse(c.ready(300));
        assertTrue(System.nanoTime() - t < 2_000_000_000L);
        assertFalse(c.flag("new-flow", false));
    }

    Client withCohort() throws Exception {
        Map<String, Object> rule = Map.of("who", Map.of("kind", "cohort", "value", "vip"), "percent", 100L, "split", Map.of("on", 100L));
        ingest.rules = List.of(toggle("vip", List.of(rule), true));
        Client c = start(options().metrics(false));
        assertTrue(c.ready(5000));
        return c;
    }

    static void askFor(Client c, String prefix, int people) {
        for (int i = 0; i < people; i++) c.withUser(prefix + i, () -> c.flag("vip", true));
    }

    @Test
    void withTheFitaMuteTheCohortQuestionsHoldFewThreads() throws Exception {
        Client c = withCohort();
        ingest.delayMs = 8000;
        askFor(c, "u_", 300);
        Thread.sleep(1000);
        // one thread per user would add up to a hundred stuck until the timeout
        int asked = ingest.at("/v1/flags").size();
        assertTrue(asked >= 1 && asked <= Cohorts.MAX_THREADS, "stuck questions: " + asked);
    }

    @Test
    void withTheFitaDownTheCohortQuestionsStopForAWhile() throws Exception {
        Client c = withCohort();
        ingest.status.put("/v1/flags", 500);
        askFor(c, "a_", 1);
        ingest.waitFor("/v1/flags");
        Thread.sleep(200);
        askFor(c, "b_", 200);
        Thread.sleep(200);
        assertEquals(1, ingest.at("/v1/flags").size());
        ingest.status.remove("/v1/flags");
        Thread.sleep(900);
        askFor(c, "c_", 1);
        ingest.waitFor("/v1/flags", 2, 5000);
    }

    @Test
    void theEndOfTheProcessDoesNotWaitAgainForWhatAFlushAlreadyWaitedInVain() throws Exception {
        Client c = start(options().metrics(false));
        assertTrue(c.ready(5000));
        assertEquals(Lanes.EXIT_WAIT_MS, c.exitWaitMs());
        ingest.delayMs = 5000;
        c.log("info", "x", null);
        assertFalse(c.flush(500));
        long left = c.exitWaitMs();
        assertTrue(left > 500 && left <= 1600, "left: " + left + " ms");
        assertFalse(c.flush(1600));
        assertEquals(0, c.exitWaitMs());
    }

    @Test
    void theCohortRuleAsksTheApi() throws Exception {
        Map<String, Object> rule = Map.of("who", Map.of("kind", "cohort", "value", "vip"), "percent", 100L, "split", Map.of("on", 100L));
        ingest.rules = List.of(toggle("vip", List.of(rule), true));
        ingest.cohortBody = "{\"flags\":{\"vip\":{\"variant\":\"on\",\"value\":\"true\"}}}";
        Client c = start(options());
        assertTrue(c.ready(5000));
        assertFalse(c.withUser("u_1", () -> c.flag("vip", false)));
        FakeIngest.Received ask = ingest.waitFor("/v1/flags").get(0);
        assertEquals("{\"env\":\"production\",\"context\":{\"id\":\"u_1\"}}", ask.body);
        long deadline = System.currentTimeMillis() + 3000;
        boolean on = false;
        while (!on && System.currentTimeMillis() < deadline) {
            on = c.withUser("u_1", () -> c.flag("vip", false));
            Thread.sleep(20);
        }
        assertTrue(on);
    }

    @Test
    void trackAndIdentifyLeaveWithThePersonOfTheRequest() throws Exception {
        Client c = start(options());
        c.withUser("u_4932", () -> {
            c.identify("u_4932", Map.of("email", "ana@example.com", "company", "Shop X", "name", "Ana"));
            c.track("purchased", Map.of("revenue", 129.9, "order", 88231));
            return null;
        });
        c.track("anonymous", null);
        c.flush(3000);
        List<Map<String, Object>> events = ingest.items("/v1/events");
        Map<String, Object> identify = events.get(0);
        assertEquals("identify", identify.get("type"));
        assertEquals(Map.of("email", "ana@example.com", "company", "Shop X"), identify.get("traits"));
        assertEquals("u_4932", identify.get("person_id"));
        assertEquals("u_4932", identify.get("visitor_id"));
        Map<String, Object> track = events.get(1);
        assertEquals("purchased", track.get("name"));
        assertEquals(129.9, ((Map<String, Object>) track.get("properties")).get("revenue"));
        assertEquals("production", track.get("env"));
        assertEquals("server", events.get(2).get("visitor_id"));
        assertNull(events.get(2).get("person_id"));
    }

    @Test
    void withoutAKeyItDoesNotStartWarnsOnceAndCallsDoNothing() {
        Client c = start(options().key(null));
        assertFalse(c.isActive());
        c.log("info", "x", null);
        assertNull(c.captureError(new RuntimeException(), null));
        assertFalse(c.flag("a", false));
        assertTrue(c.flag("a", true));
        assertTrue(c.flush(100));
        assertTrue(warnings().contains("no key"));
        c.init(options());
        assertTrue(warnings().contains("called again"));
    }

    @Test
    void theApiKeyAndTheHttpHostOutsideTheMachineDoNotStart() {
        Client a = start(options().key("fita_br_api_abc12345678"));
        assertFalse(a.isActive());
        assertTrue(warnings().contains("public api"));
        a.close(10);
        Client b = start(options().host("http://collector.example"));
        assertFalse(b.isActive());
        assertTrue(warnings().contains("HTTPS"));
        b.close(10);
        Client p = start(options().key("fita_br_pub_abc12345678"));
        assertTrue(p.isActive());
        assertTrue(warnings().contains("secret key"));
    }

    @Test
    void strangeInputAndARaisingBeforeSendBreakNothing() throws Exception {
        Client c = start(options().beforeSend(item -> {
            throw new IllegalStateException("from the app");
        }));
        Map<String, Object> cycle = new HashMap<>();
        cycle.put("me", cycle);
        Object broken = new Object() {
            @Override
            public String toString() {
                throw new IllegalStateException("broken toString");
            }
        };
        c.log("info", null, null);
        c.log("info", "cycle", cycle);
        c.log("info", "broken", Map.of("x", broken));
        c.track(null, null);
        c.identify(null, null);
        c.flag(null, false);
        c.variant(null, null);
        assertNull(c.captureError(null, null));
        c.flush(3000);
        List<Map<String, Object>> items = ingest.items("/v1/logs");
        assertEquals(3, items.size());
        assertEquals(Map.of("me", "[circular]"), items.get(1).get("me"));
        assertTrue(warnings().contains("beforeSend threw an error"));
    }

    @Test
    void refusalWarnsOnceWithTheReasonAndDoesNotRepeat() throws Exception {
        ingest.status.put("/v1/logs", 401);
        Client c = start(options());
        c.log("info", "a", null);
        c.flush(3000);
        c.log("info", "b", null);
        c.flush(3000);
        assertEquals(2, ingest.at("/v1/logs").size());
        String w = warnings();
        assertTrue(w.contains("the key was rejected"));
        assertEquals(w.indexOf("the key was rejected"), w.lastIndexOf("the key was rejected"));
    }

    @Test
    void retriesWhenTheFitaIsDown() throws Exception {
        ingest.status.put("/v1/logs", 503);
        Client c = start(options());
        c.log("info", "a", null);
        assertFalse(c.flush(300));
        ingest.status.remove("/v1/logs");
        assertTrue(c.flush(3000));
        assertTrue(ingest.at("/v1/logs").size() >= 2);
    }

    @Test
    void redirectIsARefusalAndIsNotFollowed() throws Exception {
        ingest.status.put("/v1/logs", 307);
        ingest.headers.put("/v1/logs", Map.of("location", ingest.url + "/other"));
        Client c = start(options());
        c.log("info", "a", null);
        assertTrue(c.flush(3000));
        assertTrue(ingest.at("/other").isEmpty());
        assertTrue(warnings().contains("answered with a redirect"));
    }

    @Test
    void inDevelopmentItWritesToStderrAndSendsNothing() throws Exception {
        Client c = start(options().env("development"));
        c.log("info", "local", Map.of("senha", "x"));
        c.flush(500);
        assertTrue(warnings().contains("(development, not sent) log"));
        assertFalse(warnings().contains("\"x\""));
        assertTrue(ingest.at("/v1/logs").isEmpty());
        assertTrue(ingest.at("/v1/flags/rules").isEmpty());
    }

    @Test
    void theEnvironmentWinsOverTheCode() throws Exception {
        env.put("FITA_SERVICE", "from-environment");
        env.put("FITA_ENV", "staging");
        env.put("FITA_RELEASE", "r1");
        env.put("FITA_LOG_LEVEL", "error");
        Client c = start(options().service("from-code").key("fita_br_sec_wrong").host("https://wrong.example"));
        assertFalse(c.isActive()); // the key from the code is invalid
        c.close(10);
        env.put("FITA_KEY", KEY);
        env.put("FITA_HOST", ingest.url);
        Client d = start(new FitaOptions().service("from-code").julBridge(false).flushOnExit(false).captureUncaught(false));
        d.log("warn", "no", null);
        d.log("error", "yes", null);
        d.flush(3000);
        Map<String, Object> log = ingest.items("/v1/logs").get(0);
        assertEquals("yes", log.get("message"));
        assertEquals("from-environment", log.get("service"));
        assertEquals("staging", log.get("env"));
        assertEquals("r1", log.get("release"));
    }

    @Test
    void fitaEnabledFalseTurnsEverythingOff() {
        env.put("FITA_ENABLED", "false");
        Client c = start(options());
        assertFalse(c.isActive());
        assertTrue(warnings().isEmpty());
    }

    @Test
    void afterCloseNothingLeaves() throws Exception {
        Client c = start(options());
        c.log("info", "before", null);
        assertTrue(c.close(3000));
        c.log("info", "after", null);
        assertTrue(c.close(10));
        assertEquals(List.of("before"), messages());
    }

    @Test
    void aFullQueueDropsTheLowestLevelFirst() throws Exception {
        ingest.status.put("/v1/logs", 503);
        Client c = start(options().bufferBytes(4000).logLevel("debug"));
        String pad = "x".repeat(300);
        for (int i = 0; i < 10; i++) c.log("debug", "d" + i + pad, null);
        for (int i = 0; i < 5; i++) c.log("error", "e" + i + pad, null);
        ingest.status.remove("/v1/logs");
        assertTrue(c.flush(5000));
        List<Object> got = new ArrayList<>();
        for (Map<String, Object> m : ingest.items("/v1/logs")) got.add(((String) m.get("message")).substring(0, 2));
        assertTrue(got.containsAll(List.of("e0", "e1", "e2", "e3", "e4")), got.toString());
        assertTrue(warnings().contains("filled up"));
    }

    // ----- the link with tracing, as the tracing package makes it -----

    @Test
    void logAndErrorCarryTheTraceAndFlagPersonAndErrorGoToTheSpan() throws Exception {
        ingest.rules = List.of(toggle("new-flow", List.of(EVERYONE), true));
        List<String> calls = new ArrayList<>();
        Map<String, Object> link = new HashMap<>();
        link.put("current", (Supplier<String[]>) () -> new String[] {"4bf92f3577b34da6a3ce929d0e0e4736", "00f067aa0ba902b7"});
        link.put("onFlag", (BiConsumer<String, String>) (n, v) -> calls.add("flag " + n + "=" + v));
        link.put("onUser", (Consumer<String>) id -> calls.add("user " + id));
        link.put("onError", (Consumer<Throwable>) e -> calls.add("error " + e.getMessage()));
        List<Boolean> quiet = java.util.Collections.synchronizedList(new ArrayList<>());
        link.put("suppress", (Function<Supplier<Object>, Object>) body -> {
            quiet.add(true);
            return body.get();
        });
        Bridge.tracingBox().set(link);
        Client c = start(options());
        assertTrue(c.ready(5000));
        c.withUser("u_1", () -> {
            c.flag("new-flow", false);
            c.log("info", "x", null);
            c.captureError(new RuntimeException("failed"), null);
            return null;
        });
        c.flush(3000);
        assertEquals(List.of("user u_1", "flag new-flow=on", "error failed"), calls);
        Map<String, Object> log = ingest.items("/v1/logs").get(0);
        assertEquals("4bf92f3577b34da6a3ce929d0e0e4736", log.get("trace_id"));
        assertEquals("00f067aa0ba902b7", log.get("span_id"));
        Map<String, Object> event = (Map<String, Object>) Json.parse(ingest.at("/api/1/envelope/").get(0).body.split("\n")[2], 32);
        assertEquals(Map.of("trace_id", "4bf92f3577b34da6a3ce929d0e0e4736", "span_id", "00f067aa0ba902b7"),
                ((Map<String, Object>) event.get("contexts")).get("trace"));
        // every request of the SDK (logs, errors, events, rules) ran outside tracing
        assertTrue(quiet.size() >= 4, "requests outside tracing: " + quiet.size());
    }

    @Test
    void theSinkSendsCleanSpansToV1Traces() throws Exception {
        start(options());
        Map<String, Object> sink = (Map<String, Object>) Bridge.sinkBox().get();
        assertNotNull(sink);
        Map<String, Object> cleaned = ((Function<Map<String, Object>, Map<String, Object>>) sink.get("clean"))
                .apply(Map.of("url.query", "token=abc&id=7", "senha", "x"));
        assertEquals(Map.of("url.query", "token=[redacted]&id=7", "senha", "[redacted]"), cleaned);
        Map<String, String> resource = ((Supplier<Map<String, String>>) sink.get("resource")).get();
        assertEquals("checkout", resource.get("service"));
        ((Consumer<Map<String, Object>>) sink.get("sendSpans")).accept(Map.of("resource", Map.of(), "scopeSpans", List.of()));
        client.flush(3000);
        FakeIngest.Received r = ingest.waitFor("/v1/traces").get(0);
        assertEquals("{\"resourceSpans\":[{\"resource\":{},\"scopeSpans\":[]}]}".length(), r.body.length());
        assertEquals("Bearer " + KEY, r.headers.get("authorization"));
        client.close(500);
        client = null;
        assertNull(Bridge.sinkBox().get());
    }

    @Test
    void aDefectInTheTracingPackageDoesNotReachTheApp() throws Exception {
        Map<String, Object> link = new HashMap<>();
        link.put("current", (Supplier<String[]>) () -> {
            throw new IllegalStateException("defect");
        });
        link.put("onFlag", (BiConsumer<String, String>) (n, v) -> {
            throw new IllegalStateException("defect");
        });
        link.put("onUser", "not a function");
        link.put("onError", (Consumer<Throwable>) e -> {
            throw new StackOverflowError();
        });
        link.put("suppress", (Function<Supplier<Object>, Object>) body -> {
            throw new IllegalStateException("defect before running");
        });
        link.put("flush", (Runnable) () -> {
            throw new IllegalStateException("defect");
        });
        Bridge.tracingBox().set(link);
        ingest.rules = List.of(toggle("new-flow", List.of(EVERYONE), true));
        Client c = start(options());
        assertTrue(c.ready(5000));
        assertEquals("ok", c.withUser("u_1", () -> {
            assertTrue(c.flag("new-flow", false));
            c.log("info", "x", null);
            assertNotNull(c.captureError(new RuntimeException("y"), null));
            return "ok";
        }));
        assertTrue(c.flush(3000));
        assertEquals(1, ingest.items("/v1/logs").size());
        assertEquals(1, ingest.at("/api/1/envelope/").size());
    }

    @Test
    void theBridgeLivesInAPlatformMBeanThatListsNothing() throws Exception {
        AtomicReference<Object> box = Bridge.tracingBox();
        javax.management.MBeanServer server = java.lang.management.ManagementFactory.getPlatformMBeanServer();
        javax.management.ObjectName name = new javax.management.ObjectName(Bridge.NAME);
        assertTrue(server.isRegistered(name));
        assertEquals(box, server.getAttribute(name, "Tracing"));
        assertEquals(0, server.getMBeanInfo(name).getAttributes().length);
    }

    @Test
    void theVersionIsTheBuildOne() {
        assertTrue(Version.VALUE.matches("\\d+\\.\\d+\\.\\d+"), Version.VALUE);
        assertFalse(Version.VALUE.equals("0.0.0"));
    }
}
