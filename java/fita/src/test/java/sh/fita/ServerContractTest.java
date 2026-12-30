package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.ByteArrayOutputStream;
import java.io.PrintStream;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.regex.Pattern;
import org.junit.jupiter.api.Test;

/** The part of the shared contract that is about servers, read from the files in {@code contract/}. */
@SuppressWarnings("unchecked")
class ServerContractTest {
    private static int number(Object n) {
        return ((Number) n).intValue();
    }

    private static List<Map<String, Object>> cases(String file, String key, int atLeast) throws Exception {
        List<Map<String, Object>> out = ContractTest.list(ContractTest.load(file), key);
        assertTrue(out.size() >= atLeast, file + " " + key);
        return out;
    }

    // a text, or an expression
    private static List<Object> patterns(Object given) {
        List<Object> out = new ArrayList<>();
        if (given == null) return out;
        for (Object p : (List<Object>) given) out.add(p instanceof Map ? Pattern.compile((String) ((Map<String, Object>) p).get("regex")) : p);
        return out;
    }

    private static Guard silent() {
        return new Guard(new PrintStream(new ByteArrayOutputStream()));
    }

    private static Config config(FitaOptions o, Map<String, String> env, Guard guard) {
        return Config.read(o.key(WithClient.KEY).service("checkout").env("staging").release("v1"), env::get, guard);
    }

    @Test
    void flagRules() throws Exception {
        for (Map<String, Object> k : cases("flag_rules.json", "cases", 9)) {
            Map<String, Map<String, Object>> got = FlagRules.read(k.get("body"));
            Object keys = ((Map<String, Object>) k.get("expected")).get("keys");
            assertEquals(keys, got == null ? null : new ArrayList<>(got.keySet()), (String) k.get("name"));
        }
    }

    @Test
    void devices() throws Exception {
        for (Map<String, Object> k : cases("devices.json", "cases", 10)) {
            assertEquals(k.get("expected"), Device.of((String) k.get("user_agent")), (String) k.get("user_agent"));
        }
    }

    @Test
    void person() throws Exception {
        for (Map<String, Object> k : cases("person.json", "contexts", 6)) {
            Map<String, Object> user = null;
            if (k.get("id") != null) {
                user = Person.traits((Map<String, Object>) k.get("traits"));
                user.put("id", k.get("id"));
            }
            assertEquals(k.get("expected"), Person.context(user, (String) k.get("request_device")), (String) k.get("name"));
        }
        for (Map<String, Object> k : cases("person.json", "ids", 9)) {
            Object id = k.get("id"); // in Java, the id is a text
            assertEquals(k.get("expected"), Person.id(id == null ? null : id.toString()), (String) k.get("name"));
        }
        for (Map<String, Object> k : cases("person.json", "kept", 2)) {
            assertEquals(k.get("expected"), Person.kept(Person.traits((Map<String, Object>) k.get("traits")), (List<String>) k.get("keep_properties")),
                    (String) k.get("name"));
        }
    }

    @Test
    void burst() throws Exception {
        Map<String, Object> usual = (Map<String, Object>) ContractTest.load("burst.json").get("default");
        assertEquals(number(usual.get("max")), Burst.MAX);
        assertEquals(number(usual.get("period_ms")), Burst.PERIOD_MS);
        for (Map<String, Object> k : cases("burst.json", "cases", 9)) {
            Map<String, Object> limits = (Map<String, Object>) k.get("limits");
            Burst burst = new Burst(number(limits.get("max")), number(limits.get("period_ms")));
            List<Object> logs = (List<Object>) k.get("logs");
            List<Object> levels = (List<Object>) k.get("levels");
            List<Object> kept = new ArrayList<>();
            List<Object> summaries = new ArrayList<>();
            boolean flushed = k.get("flush_at") == null;
            for (int i = 0; i < logs.size(); i++) {
                if (!flushed && number(logs.get(i)) > number(k.get("flush_at"))) {
                    flushed = drain(burst, summaries);
                }
                String level = levels == null ? "info" : (String) levels.get(i);
                Burst.Entry entry = burst.admit(number(logs.get(i)), Logs.LEVELS.get(level) >= Logs.LEVELS.get("warn"));
                if (entry.dropped > 0) summaries.add(Map.of("before", (long) i, "dropped", (long) entry.dropped));
                if (entry.keep) kept.add((long) i);
            }
            if (!flushed) drain(burst, summaries);
            assertEquals(k.get("kept"), kept, (String) k.get("name"));
            assertEquals(k.get("summaries"), summaries, (String) k.get("name"));
        }
    }

    private static boolean drain(Burst burst, List<Object> summaries) {
        int dropped = burst.drain();
        if (dropped > 0) summaries.add(Map.of("before", "flush", "dropped", (long) dropped));
        return true;
    }

    @Test
    void breadcrumbs() throws Exception {
        Map<String, Object> c = ContractTest.load("breadcrumbs.json");
        assertEquals(number(c.get("max")), Trail.MAX);
        assertEquals(number(c.get("message_max")), Trail.MAX_MESSAGE);
        for (Map.Entry<String, Object> level : ((Map<String, Object>) c.get("levels")).entrySet()) {
            Trail trail = new Trail();
            trail.log(level.getKey(), "x", null, Redact.Policy.defaults());
            assertEquals(level.getValue(), trail.values().get(0).get("level"));
        }
        for (Map<String, Object> k : cases("breadcrumbs.json", "urls", 10)) {
            assertEquals(k.get("expected"), Address.clean((String) k.get("input"), false), (String) k.get("name"));
            assertEquals(k.get("full"), Address.clean((String) k.get("input"), true), "whole: " + k.get("name"));
        }
        for (Object host : (List<Object>) c.get("secret_hosts")) {
            String name = ((String) host).replace("*", "acme");
            assertEquals("https://" + name + "/[redacted]", Address.clean("https://" + name + "/a/b", false));
        }
    }

    @Test
    void ignoreErrors() throws Exception {
        for (Map<String, Object> k : cases("ignore_errors.json", "cases", 7)) {
            Map<String, Object> error = (Map<String, Object>) k.get("error");
            IgnoredErrors ignored = new IgnoredErrors(patterns(k.get("patterns")), silent());
            assertEquals(k.get("ignored"), ignored.matches((String) error.get("type"), (String) error.get("message")), (String) k.get("name"));
        }
    }

    @Test
    void targets() throws Exception {
        for (Map<String, Object> k : cases("targets.json", "cases", 12)) {
            List<Object> targets = Config.targets(patterns(k.get("targets")), silent());
            assertEquals(k.get("expected"), Address.isTarget((String) k.get("url"), targets), (String) k.get("name"));
        }
        for (Map<String, Object> k : cases("targets.json", "env", 5)) {
            ByteArrayOutputStream err = new ByteArrayOutputStream();
            Guard guard = new Guard(new PrintStream(err, true));
            List<Object> code = (List<Object>) k.get("code");
            Map<String, String> env = new HashMap<>();
            if (k.get("env") != null) env.put("FITA_TRACE_PROPAGATION_TARGETS", (String) k.get("env"));
            FitaOptions o = new FitaOptions();
            // the option takes texts: what is not one cannot even be written, except for null
            boolean texts = code == null || code.stream().allMatch(t -> t instanceof String);
            List<Object> got = texts && code != null ? config(o.tracePropagationTargets(code.toArray(new String[0])), env, guard).targets
                    : texts ? config(o, env, guard).targets : Config.targets(code, guard);
            assertEquals(k.get("expected"), got, (String) k.get("name"));
            assertEquals(Boolean.TRUE.equals(k.get("warns")), err.size() > 0, (String) k.get("name"));
        }
    }

    /** An error with what a driver's has, by the getters. */
    public static class Driver extends RuntimeException {
        private static final long serialVersionUID = 1L;
        private final transient Map<String, Object> carries;

        Driver(String message, Throwable cause, Map<String, Object> carries) {
            super(message, cause);
            this.carries = carries;
        }

        public Object getCode() {
            return carries.get("code");
        }

        public Object getErrno() {
            return carries.get("errno");
        }

        public Object getSyscall() {
            return carries.get("syscall");
        }

        public Object getAddress() {
            return carries.get("address");
        }

        public Object getPort() {
            return carries.get("port");
        }

        public Object getStatus() {
            return carries.get("status");
        }

        public Object getTable() {
            return carries.get("table");
        }

        public Object getConstraint() {
            return carries.get("constraint");
        }

        public Object getDetail() {
            return carries.get("detail");
        }

        public Object getSql() {
            return carries.get("sql");
        }
    }

    @Test
    void errorDetails() throws Exception {
        Map<String, Object> c = ContractTest.load("error_details.json");
        assertEquals(c.get("names"), ErrorDetails.NAMES);
        assertEquals(number(c.get("max_text")), ErrorDetails.MAX_TEXT);
        assertEquals(number(c.get("max_errors")), ErrorDetails.MAX_ERRORS);
        assertEquals(c.get("nothing"), Errors.NOTHING);
        for (Map<String, Object> k : cases("error_details.json", "cases", 5)) {
            List<Map<String, Object>> chain = (List<Map<String, Object>>) k.get("chain");
            Throwable error = null;
            for (int i = chain.size() - 1; i >= 0; i--) error = new Driver("x", error, chain.get(i));
            Map<String, Object> got = new HashMap<>();
            ErrorDetails.of(error).forEach((name, value) -> got.put("error." + name, value));
            assertEquals(k.get("expected"), got, (String) k.get("name"));
        }
        for (Map<String, Object> k : cases("error_details.json", "groups", 2)) {
            RuntimeException group = new RuntimeException((String) k.get("message"));
            for (Object inner : (List<Object>) k.get("errors")) group.addSuppressed(new RuntimeException((String) inner));
            List<Object> got = new ArrayList<>();
            for (Map<String, Object> value : Errors.exceptionValues(group)) got.add(value.get("value"));
            assertEquals(k.get("expected"), got, (String) k.get("name"));
        }
    }

    @Test
    void heartbeats() throws Exception {
        assertEquals(number(ContractTest.load("heartbeats.json").get("max_slug")), Heartbeats.MAX_SLUG);
        Heartbeats heartbeats = new Heartbeats(config(new FitaOptions(), Map.of(), silent()), null, silent());
        for (Map<String, Object> k : cases("heartbeats.json", "cases", 7)) {
            HeartbeatStatus status = "error".equals(k.get("status")) ? HeartbeatStatus.ERROR : HeartbeatStatus.OK;
            Double took = k.get("duration_ms") == null ? null : ((Number) k.get("duration_ms")).doubleValue();
            Map<String, Object> got = heartbeats.body((String) k.get("slug"), status, took);
            Map<String, Object> want = (Map<String, Object>) k.get("expected");
            if (want == null) {
                assertNull(got, (String) k.get("name"));
                continue;
            }
            assertTrue(((String) got.remove("check_in_id")).matches("[0-9a-f]{32}"));
            assertEquals("staging", got.remove("environment"));
            assertEquals("v1", got.remove("release"));
            assertEquals(want, got, (String) k.get("name"));
        }
    }

    @Test
    void routine() throws Exception {
        assertEquals(ContractTest.load("routine.json").get("default_paths"), Routine.DEFAULT_PATHS);
        for (Map<String, Object> k : cases("routine.json", "cases", 15)) {
            List<String> paths = Routine.paths((List<String>) k.get("extra"), Boolean.TRUE.equals(k.get("routine")));
            assertEquals(k.get("expected"), Routine.isIgnored((String) k.get("path"), paths), (String) k.get("path"));
        }
        for (Map<String, Object> k : cases("routine.json", "env", 3)) {
            assertEquals(k.get("expected"), Routine.split((String) k.get("value")), (String) k.get("note"));
        }
    }

    @Test
    void staticAssets() throws Exception {
        Map<String, Object> c = ContractTest.load("static-assets.json");
        for (Object e : (List<Object>) c.get("extensions")) assertTrue(Routine.isStaticFile("GET", "/a/b." + e), (String) e);
        for (String key : new String[] {"metadata_paths", "build_files"}) {
            for (Object p : (List<Object>) c.get(key)) assertTrue(Routine.isStaticFile("GET", (String) p), (String) p);
        }
        for (Object f : (List<Object>) c.get("build_folders")) assertTrue(Routine.isStaticFile("GET", f + "chunk"), (String) f);
        for (Map<String, Object> k : cases("static-assets.json", "cases", 10)) {
            Routine routine = new Routine(List.of(), !Boolean.FALSE.equals(k.get("ignore_static_assets")));
            assertEquals(k.get("expected"), routine.covers((String) k.get("method"), (String) k.get("path")), (String) k.get("note"));
        }
        for (Map<String, Object> k : cases("static-assets.json", "env", 5)) {
            assertEquals(k.get("expected"), Config.choice((String) k.get("value")), (String) k.get("note"));
        }
    }

    @Test
    void logLines() throws Exception {
        Map<String, Object> c = ContractTest.load("log-lines.json");
        Map<String, Object> names = (Map<String, Object>) c.get("names");
        assertEquals(names.get("message"), LogLine.MESSAGE_NAMES);
        assertEquals(names.get("level"), LogLine.LEVEL_NAMES);
        assertEquals(names.get("time"), LogLine.TIME_NAMES);
        assertEquals(names.get("levels"), LogLine.LEVELS);
        assertEquals(number(c.get("max_bytes")), LogLine.MAX_BYTES);
        for (Map<String, Object> k : cases("log-lines.json", "cases", 20)) {
            LogLine got = LogLine.read((String) k.get("line"), (String) k.get("level"));
            Map<String, Object> want = (Map<String, Object>) k.get("expected");
            // what is not an object stays as it came
            if (want.get("fields") == null) {
                assertNull(got, (String) k.get("name"));
                continue;
            }
            assertEquals(Arrays.asList(want.get("message"), want.get("level"), want.get("fields")),
                    Arrays.asList(got.message, got.level, Redact.redact(got.fields, Redact.Policy.defaults())), (String) k.get("name"));
        }
    }

    @Test
    void sending() throws Exception {
        Map<String, Object> c = ContractTest.load("sending.json");
        assertEquals(number(c.get("errors_at_once")), Lanes.ERRORS_AT_ONCE);
        Map<String, Object> k = (Map<String, Object>) c.get("case");
        try (FakeIngest ingest = new FakeIngest()) {
            ingest.delayMs = number(k.get("answer_ms"));
            Client client = new Client(new PrintStream(new ByteArrayOutputStream()), Map.<String, String>of()::get);
            client.init(new FitaOptions().key(WithClient.KEY).host(ingest.url).julBridge(false).flushOnExit(false).captureUncaught(false));
            for (int i = 0; i < number(k.get("errors")); i++) client.captureError(new IllegalStateException("e" + i), null);
            assertTrue(client.close(number(k.get("within_ms"))));
            assertEquals(number(k.get("errors")), ingest.errors().size());
        }
    }
}
