package sh.fita.android;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.regex.Pattern;

/**
 * The contract shared by every SDK ({@code contract/*.json}), checked case by case. It runs in the JVM tests
 * ({@code ContractTest}) and on real Android, through the end-to-end test app
 * ({@code e2e/android.sh contract}), reading the contract files, and not a copy: Android's regex is ICU's, and
 * not Java's, and redaction has to give the same result on both.
 *
 * <p>{@code flags.json} is left out: it is the flag decision on the server, with the rules in memory. In the
 * app, Fita is the one that decides, and the SDK only reads the response ({@code POST /v1/flags}).
 */
@SuppressWarnings("unchecked")
final class Contract {
    private Contract() {}

    /** Where the contract files come from. */
    interface Source {
        byte[] read(String name) throws Exception;
    }

    /** The result: how many cases ran and what failed (empty when everything passed). */
    static final class Result {
        int cases;
        final List<String> failures = new ArrayList<>();
        /** How long each text built to hang the search took. */
        final List<String> times = new ArrayList<>();

        void expect(Object want, Object got, String what) {
            cases++;
            if (want == null ? got != null : !want.equals(got)) failures.add(what + ": expected " + want + ", got " + got);
        }

        void expectTrue(boolean ok, String what) {
            cases++;
            if (!ok) failures.add(what);
        }
    }

    static Map<String, Object> load(Source source, String name) throws Exception {
        return (Map<String, Object>) Json.parse(source.read(name), 16 * 1024 * 1024, 64);
    }

    static List<Map<String, Object>> list(Map<String, Object> m, String key) {
        Object v = m.get(key);
        return v instanceof List ? (List<Map<String, Object>>) v : Collections.<Map<String, Object>>emptyList();
    }

    private static Object or(Map<String, Object> m, String key, Object fallback) {
        Object v = m.get(key);
        return v != null ? v : fallback;
    }

    static Result check(Source source) throws Exception {
        Result r = new Result();
        redact(load(source, "redact.json"), r);
        driverText(load(source, "driver_text.json"), r);
        spaces(load(source, "redact.json"), r);
        keys(load(source, "keys.json"), r);
        errors(load(source, "errors.json"), r);
        errorDetails(load(source, "error_details.json"), r);
        ignoreErrors(load(source, "ignore_errors.json"), r);
        text(load(source, "text.json"), r);
        person(load(source, "person.json"), r);
        burst(load(source, "burst.json"), r);
        deviceSpans(load(source, "device_spans.json"), r);
        r.expect(((Number) load(source, "sending.json").get("errors_at_once_device")).intValue(), Lanes.ERRORS_AT_ONCE, "errors at once");
        return r;
    }

    /**
     * The text that leaves is always valid Unicode. The SDK cuts by character, and not by UTF-16 unit: from the
     * {@code cut} cases, what holds is that no cap leaves half of one; and the {@code broken} ones all run, in
     * the value and in the field name, next to a good item.
     */
    static void text(Map<String, Object> c, Result r) throws Exception {
        for (Map<String, Object> k : list(c, "cut")) {
            String whole = (String) k.get("text");
            for (int max = 0; max <= whole.length(); max++) {
                String got = Text.cut(whole, max);
                r.expectTrue(whole.startsWith(got) && got.codePointCount(0, got.length()) <= max && got.equals(fixed(got)),
                        "the cut at " + max + ": " + k.get("name"));
            }
        }
        int ran = 0;
        for (Map<String, Object> k : list(c, "broken")) {
            if (!(k.get("utf16") instanceof List)) continue;
            ran++;
            StringBuilder broken = new StringBuilder();
            for (Object unit : (List<Object>) k.get("utf16")) broken.append((char) ((Number) unit).intValue());
            Map<String, Object> bad = new LinkedHashMap<>();
            bad.put("message", broken.toString());
            bad.put("field " + broken, 1L);
            List<Object> batch = new ArrayList<>();
            batch.add("good");
            batch.add(bad);
            List<Object> got = (List<Object>) Json.parse(Json.writeBytes(batch), 4096, 8);
            r.expect("good", got.get(0), "the good item in the batch: " + k.get("name"));
            r.expect(k.get("expected"), ((Map<String, Object>) got.get(1)).get("message"), "the value: " + k.get("name"));
            r.expectTrue(((Map<String, Object>) got.get(1)).containsKey("field " + k.get("expected")), "the field name: " + k.get("name"));
        }
        r.expectTrue(ran >= 8, "the broken text cases");
    }

    /** From what happened in the app to the span, the two cleanings, how much Fita asks for and which ones go. */
    private static void deviceSpans(Map<String, Object> c, Result r) throws Exception {
        for (Map<String, Object> k : list(c, "cases")) {
            Map<String, Object> want = (Map<String, Object>) k.get("span");
            long at = Long.parseLong((String) want.get("startTimeUnixNano")) / 1_000_000;
            Span span = happened((Map<String, Object>) k.get("happened"), at);
            Map<String, Object> clean = Redact.redactItem("span", span.data(), Redact.Policy.defaults());
            r.expect(want, Json.parse(span.otlp(clean, (String) want.get("traceId"), (String) want.get("spanId")), 1 << 16, 16), "span: " + k.get("name"));
        }
        for (Map<String, Object> k : list(c, "urls")) {
            SpanAddress got = SpanAddress.of((String) k.get("input"));
            r.expect(k.get("expected"), got == null ? "" : got.url, "a span's address: " + k.get("input"));
        }
        for (Map<String, Object> k : list(c, "screens")) r.expect(k.get("expected"), SpanAddress.screen((String) k.get("input")), "a span's screen: " + k.get("input"));
        for (Map<String, Object> k : list((Map<String, Object>) c.get("settings"), "cases")) {
            boolean on = Boolean.TRUE.equals(k.get("consent")) && ((Map<String, Object>) k.get("code")).isEmpty();
            // consent and the option of the code are the client's (TracesTest)
            if (on) r.expect(((Number) k.get("rate")).doubleValue(), AppSettings.rate(AppSettings.part(k.get("answer"), "traces").get("sample_rate")), "how much: " + k.get("name"));
        }
        for (Map<String, Object> k : list((Map<String, Object>) c.get("sending"), "cases")) {
            boolean[] sent = new boolean[1];
            Tracer tracer = new Tracer(new Visit(new Store(null), true), (ids, span) -> sent[0] = true);
            tracer.rate(((Number) k.get("rate")).doubleValue());
            int status = Boolean.TRUE.equals(k.get("error")) ? 503 : 200;
            tracer.finish(new Tracer.Ids((String) k.get("trace_id"), "f17af17a00000001"), Span.request("GET", "https://api.example.com/", null, status, null, 0, 0, ""));
            r.expect(k.get("sent"), sent[0], "is it sent: " + k);
        }
        r.expectTrue(new Tracer.Ids().span.matches(c.get("span_id_prefix") + "[0-9a-f]{8}"), "the mark of a device's span");
    }

    private static Span happened(Map<String, Object> what, long at) {
        long nanos = ((Number) what.get("ms")).longValue() * 1_000_000;
        String session = "visit0001";
        if ("app.start".equals(what.get("kind"))) return Span.start("cold".equals(what.get("start")), at, nanos, session);
        String screen = (String) what.get("screen");
        if ("screen".equals(what.get("kind"))) return Span.screen(screen, at, nanos, session);
        int status = ((Number) or(what, "status", 0)).intValue();
        return Span.request((String) what.get("method"), (String) what.get("url"), screen, status, (String) what.get("failure"), at, nanos, session);
    }

    // the same text, if it has no half of a character
    private static String fixed(String s) {
        return new String(s.getBytes(StandardCharsets.UTF_8), StandardCharsets.UTF_8);
    }

    /** Texts built to hang the search: the time grows with the text, and no faster ({@link Growth}). */
    private static void cost(Map<String, Object> c, List<Map<String, Object>> cases, Redact.Policy policy, Result r) {
        Growth growth = new Growth((Map<String, Object>) c.get("cost_growth"));
        for (Map<String, Object> k : cases) {
            List<Object> pieces = (List<Object>) k.get("input");
            // without the text in the message: it is 33 KB
            r.expectTrue(Growth.build((List<Object>) k.get("expected"), 1).equals(Redact.redactText(Growth.build(pieces, 1), policy)),
                    "cost, the result: " + k.get("name"));
            boolean linear = growth.isLinear(pieces, text -> Redact.redactText(text, policy));
            String times = String.format(Locale.ROOT, "%.1f times longer, %.2f ms", growth.ratio, growth.millis);
            r.times.add(times + ": " + k.get("name"));
            r.expectTrue(linear, "cost: " + k.get("name") + " took " + times);
        }
    }

    /** The measure itself: a rule that is quadratic on purpose fails, each {@code ab} looking for an end that is not there. */
    private static void growth(Map<String, Object> c, Result r) {
        Growth growth = new Growth((Map<String, Object>) c.get("cost_growth"));
        List<Object> pieces = Collections.singletonList(Arrays.asList("ab", 16_000L));
        int[] ends = new int[1];
        boolean linear = growth.isLinear(pieces, text -> {
            for (int i = text.indexOf("ab"); i >= 0; i = text.indexOf("ab", i + 1)) {
                for (int end = i; end < text.length(); end++) if (text.charAt(end) == '!') ends[0]++;
            }
        });
        r.times.add(String.format(Locale.ROOT, "%.1f times longer: the quadratic rule, which fails", growth.ratio));
        r.expectTrue(!linear && ends[0] == 0, "a quadratic rule is not told from a linear one: " + growth.ratio);
    }

    /** What a driver writes in a text. No option lets it through. The {@code steps} and the {@code queries} are left out: this SDK keeps no trail and sends no spans. */
    static void driverText(Map<String, Object> c, Result r) {
        Redact.Policy policy = new Redact.Policy(null, null, Collections.singletonList("password"), false);
        List<Map<String, Object>> cases = new ArrayList<>(list(c, "passwords"));
        cases.addAll(list(c, "rows"));
        // what says that the text has a database's log is a command of MongoDB's, which only a server writes: the rule of
        // command_log.json is not on Android
        for (Map<String, Object> k : list(c, "statements")) if (!"a statement after a log of MongoDB's, in a list".equals(k.get("name"))) cases.add(k);
        // the ones with a logger are a log's, and the others are in any text
        for (Map<String, Object> k : list(c, "query_logs")) if (!k.containsKey("logger")) cases.add(k);
        r.expectTrue(cases.size() >= 305 && list(c, "statements").size() >= 78 && list(c, "query_logs").size() >= 128 && list(c, "cost").size() >= 40,
                "the cases of what a driver writes");
        for (Map<String, Object> k : cases) {
            String clean = Redact.redactText((String) k.get("input"), policy);
            r.expect(k.get("expected"), clean, "driver: " + k.get("name"));
            r.expect(clean, Redact.redactText(clean, policy), "driver, again on the redacted text: " + k.get("name"));
        }
        queries(c, policy, r);
        cost(c, list(c, "cost"), policy, r);
        growth(c, r);
    }

    /** What only the rest of the item says: the logger, the field with the parameters, the database. */
    private static void queries(Map<String, Object> c, Redact.Policy policy, Result r) {
        r.expect(c.get("query_loggers"), Arrays.asList(QueryFields.LOGGERS), "the loggers of queries");
        for (Map<String, Object> k : list(c, "query_logs")) {
            Map<String, Object> log = new LinkedHashMap<>();
            log.put("logger", or(k, "logger", "app"));
            log.put("message", k.get("input"));
            r.expect(k.get("expected"), Redact.redactItem("log", log, policy).get("message"), "query, in a log: " + k.get("name"));
        }
        List<Map<String, Object>> items = list(c, "items");
        r.expectTrue(items.size() >= 22, "the items with a query");
        for (Map<String, Object> k : items) {
            r.expect(k.get("expected"), Redact.redactItem(k.get("type"), (Map<String, Object>) k.get("input"), policy), "item: " + k.get("name"));
        }
    }

    /**
     * Besides the contract: a secret with an unusual space around it. What a space is depends on the version of the
     * system, and so this also runs on the device.
     */
    static void spaces(Map<String, Object> c, Result r) {
        Redact.Policy policy = Redact.Policy.defaults();
        List<Object> spaces = (List<Object>) ((Map<String, Object>) c.get("v2")).get("spaces");
        r.expectTrue(spaces.size() >= 24, "the spaces");
        for (Object hex : spaces) {
            char space = (char) Integer.parseInt((String) hex, 16);
            boolean usual = space == ' ' || space == '\t';
            // an unusual one is part of the value of a parameter
            every(space, r, policy, new String[][] {
                {"~key=abc&id=7", "~key=[redacted]&id=7"}, {"a~token=abc~b", usual ? "a~token=[redacted]~b" : "a~token=[redacted]"},
                {"a~Bearer~abcdefgh12~b", "a~Bearer~[redacted]~b"}, {"a~eyJhbGci.eyJzdWIi.abc~b", "a~[redacted]~b"},
                {"a~52998224725~b", "a~[redacted]~b"}, {"a~{password~:~'abc'}~b", "a~{password~:~'[redacted]'}~b"},
                {"{id=7,~password~=~abc}", "{id=7,~password~=~[redacted]}"},
            });
        }
        // what a database writes has the ones of JavaScript
        for (char space : "\t\n\u000b\f\r \u00a0\u1680\u2000\u200a\u2028\u2029\u202f\u205f\u3000\ufeff".toCharArray()) {
            every(space, r, policy, new String[][] {
                {"postgres://shop:test@db/shop~x@y", "postgres://shop:[redacted]@db/shop~x@y"},
                {"x insert~into~t~values~('ana') - y", "x insert~into~t~values~('[redacted]') - y"},
                {"DEBUG:~select~a~from~t~where~b~=~'ana'", "DEBUG:~select~a~from~t~where~b~=~'[redacted]'"},
            });
        }
        // these are not spaces anywhere
        for (char other : "\u001c\u001d\u001e\u001f\u180e\u200b".toCharArray()) {
            every(other, r, policy, new String[][] {
                {"a token=abc~def b", "a token=[redacted] b"}, {"a token=[redacted]~def b", "a token=[redacted] b"},
                {"http://a:b~c@db", "http://a:[redacted]@db"}, {"a~token=abc", "a~token=abc"},
            });
        }
    }

    private static void every(char c, Result r, Redact.Policy policy, String[][] cases) {
        for (String[] k : cases) {
            r.expect(k[1].replace('~', c), Redact.redactText(k[0].replace('~', c), policy), "U+" + Integer.toHexString(c) + ": " + k[0]);
        }
    }

    static void redact(Map<String, Object> c, Result r) {
        r.expect(c.get("redacted"), Redact.REDACTED, "the redaction text");
        for (Map<String, Object> k : list(c, "text")) {
            r.expect(k.get("expected"), Redact.redactText((String) k.get("input"), new Redact.Policy(null, null, null, Boolean.TRUE.equals(k.get("patterns")))),
                    "text: " + k.get("name"));
        }
        for (Map<String, Object> k : v2(c, "text", r)) {
            r.expect(k.get("expected"), Redact.redactText((String) k.get("input"), policy((Map<String, Object>) or(k, "options", new LinkedHashMap<>()))),
                    "text, version 2: " + k.get("name"));
        }
        List<Map<String, Object>> objects = v2(c, "objects", r);
        r.expectTrue(objects.size() >= 52, "the cases of an object turned into text");
        for (Map<String, Object> k : objects) {
            Redact.Policy policy = policy((Map<String, Object>) or(k, "options", new LinkedHashMap<String, Object>()));
            String clean = Redact.redactText((String) k.get("input"), policy);
            r.expect(k.get("expected"), clean, "object: " + k.get("name"));
            r.expect(clean, Redact.redactText(clean, policy), "object, again on the redacted text: " + k.get("name"));
        }
        List<Map<String, Object>> cost = new ArrayList<>(list(c, "cost"));
        cost.addAll(list(c, "objects_cost"));
        r.expectTrue(cost.size() >= 20, "the time cases");
        cost(c, cost, Redact.Policy.defaults(), r);
        for (Map<String, Object> k : v2(c, "fields", r)) {
            Redact.Policy policy = policy((Map<String, Object>) k.get("options"));
            r.expect(k.get("expected"), Redact.redact(k.get("input"), policy), "fields: " + k.get("name"));
            if (k.containsKey("released")) r.expect(k.get("released"), policy.released, "released: " + k.get("name"));
        }
        for (Map<String, Object> k : list(c, "limits")) {
            r.expect(k.get("expected"), Redact.redact(k.get("input"), Redact.Policy.defaults()), "limits: " + k.get("name"));
        }
        List<Map<String, Object>> ids = list(c, "ids");
        r.expectTrue(ids.size() >= 5, "the id cases");
        for (Map<String, Object> k : ids) {
            r.expect(k.get("expected"), Redact.redactItem(k.get("type"), (Map<String, Object>) k.get("input"), Redact.Policy.defaults()),
                    "ids: " + k.get("name"));
        }
    }

    // version 2 of the rule: its cases take the place of the ones it replaces. In the texts, none is replaced
    private static List<Map<String, Object>> v2(Map<String, Object> c, String key, Result r) {
        Map<String, Object> now = (Map<String, Object>) c.get("v2");
        List<Object> replaced = (List<Object>) now.get("replaces");
        List<Map<String, Object>> out = new ArrayList<>();
        if (!key.equals("text")) for (Map<String, Object> k : list(c, key)) if (!replaced.contains(k.get("name"))) out.add(k);
        List<Map<String, Object>> added = list(now, key);
        r.expectTrue(added.size() >= 4, "the cases of version 2: " + key);
        out.addAll(added);
        return out;
    }

    private static Redact.Policy policy(Map<String, Object> o) {
        List<String> fields = new ArrayList<>();
        List<Pattern> expressions = new ArrayList<>();
        for (Object f : (List<Object>) or(o, "fields", new ArrayList<>())) {
            if (f instanceof String) fields.add((String) f);
            else expressions.add(Pattern.compile((String) ((Map<String, Object>) f).get("regex")));
        }
        return new Redact.Policy(fields, expressions, (List<String>) or(o, "allow", new ArrayList<>()),
                !Boolean.FALSE.equals(o.get("patterns")));
    }

    static void keys(Map<String, Object> c, Result r) {
        for (Map<String, Object> k : list(c, "keys")) {
            Keys.Key got = Keys.parseKey((String) k.get("input"));
            Map<String, Object> want = (Map<String, Object>) k.get("expected");
            if (Boolean.TRUE.equals(want.get("error"))) {
                r.expectTrue(!got.ok(), "rejects the key " + k.get("input"));
            } else {
                r.expectTrue(got.ok(), "accepts the key " + k.get("input"));
                r.expect(want.get("value"), got.value, "the value of " + k.get("input"));
                r.expect(want.get("region"), got.region, "the region of " + k.get("input"));
                r.expect(want.get("kind"), got.kind, "the kind of " + k.get("input"));
            }
        }
        for (Map<String, Object> h : list(c, "hosts")) {
            r.expect(h.get("expected"), Keys.safeHost((String) h.get("input")), "the host " + h.get("input"));
        }
        for (Map<String, Object> g : list(c, "regions")) {
            r.expect(g.get("expected"), Keys.regionHost((String) g.get("region")), "the region " + g.get("region"));
        }
    }

    // the chain as the app sees it (the error first, then its cause), built with getCause
    static Throwable chain(List<Map<String, Object>> links) {
        Throwable cause = null;
        for (int i = links.size() - 1; i >= 0; i--) cause = new RuntimeException((String) links.get(i).get("value"), cause);
        return cause;
    }

    static void errors(Map<String, Object> c, Result r) throws Exception {
        for (Map<String, Object> k : list(c, "chains")) {
            List<Map<String, Object>> got = Errors.exceptionValues(chain((List<Map<String, Object>>) k.get("chain")));
            List<Map<String, Object>> want = (List<Map<String, Object>>) k.get("expected");
            r.expect(want.size(), got.size(), "the length of the chain: " + k.get("name"));
            for (int i = 0; i < Math.min(want.size(), got.size()); i++) {
                // the type, in Java, is the class's; what the contract checks is the order, by the message
                r.expect(want.get(i).get("value"), got.get(i).get("value"), "the chain: " + k.get("name"));
            }
        }
        for (Map<String, Object> k : list(c, "envelopes")) {
            Map<String, Object> event = (Map<String, Object>) k.get("event");
            byte[] env = Errors.envelope(event);
            String[] lines = new String(env, StandardCharsets.UTF_8).split("\n", -1);
            Map<String, Object> item = (Map<String, Object>) Json.parse(lines[1], 8);
            long want = ((Number) k.get("expected_length")).longValue();
            r.expect(want, ((Number) item.get("length")).longValue(), "the envelope's length");
            r.expect(want, (long) Json.writeBytes(event).length, "the event's bytes");
            r.expect("", lines[3], "the end of the envelope");
        }
    }

    /** An error of the app with what the case puts on it, each one in a getter. */
    static final class Detailed extends RuntimeException {
        private static final long serialVersionUID = 1L;
        private final transient Map<String, Object> on;

        Detailed(Map<String, Object> on, Throwable cause) {
            super("failed", cause);
            this.on = on;
        }

        public Object getCode() { return on.get("code"); }
        public Object getErrno() { return on.get("errno"); }
        public Object getSyscall() { return on.get("syscall"); }
        public Object getHostname() { return on.get("hostname"); }
        public Object getAddress() { return on.get("address"); }
        public Object getPort() { return on.get("port"); }
        public Object getStatus() { return on.get("status"); }
        public Object getStatusCode() { return on.get("statusCode"); }
        public Object getSeverity() { return on.get("severity"); }
        public Object getSqlState() { return on.get("sqlState"); }
        public Object getSchema() { return on.get("schema"); }
        public Object getTable() { return on.get("table"); }
        public Object getColumn() { return on.get("column"); }
        public Object getConstraint() { return on.get("constraint"); }
        public Object getDetail() { return on.get("detail"); }
        public Object getSql() { return on.get("sql"); }
        public Object getQuery() { return on.get("query"); }
        public Object getConfig() { return on.get("config"); }
    }

    static void errorDetails(Map<String, Object> c, Result r) {
        r.expect(c.get("names"), ErrorDetails.NAMES, "the names of an error's details");
        r.expect(((Number) c.get("max_text")).intValue(), ErrorDetails.MAX_TEXT, "a detail's size");
        r.expect(((Number) c.get("max_errors")).intValue(), ErrorDetails.MAX_ERRORS, "how many errors");
        for (Map<String, Object> k : list(c, "cases")) {
            Throwable error = null;
            List<Map<String, Object>> links = list(k, "chain");
            for (int i = links.size() - 1; i >= 0; i--) error = new Detailed(links.get(i), error);
            Map<String, Object> got = new LinkedHashMap<>();
            for (Map.Entry<String, Object> e : ErrorDetails.of(error).entrySet()) got.put("error." + e.getKey(), e.getValue());
            r.expect(k.get("expected"), got, "details: " + k.get("name"));
        }
        for (Map<String, Object> k : list(c, "groups")) {
            Throwable group = new IllegalStateException((String) k.get("message"));
            for (Object m : (List<Object>) k.get("errors")) group.addSuppressed(new RuntimeException((String) m));
            r.expect(k.get("expected"), messages(group), "group: " + k.get("name"));
        }
        List<Object> nothing = new ArrayList<>();
        nothing.add(c.get("nothing") + " (null)");
        r.expect(nothing, messages(null), "capturing nothing");
    }

    private static List<Object> messages(Throwable error) {
        List<Object> out = new ArrayList<>();
        for (Map<String, Object> v : Errors.exceptionValues(error)) out.add(v.get("value"));
        return out;
    }

    static void ignoreErrors(Map<String, Object> c, Result r) {
        for (Map<String, Object> k : list(c, "cases")) {
            List<Object> patterns = new ArrayList<>();
            for (Object p : (List<Object>) k.get("patterns")) {
                patterns.add(p instanceof String ? p : Pattern.compile((String) ((Map<String, Object>) p).get("regex")));
            }
            Map<String, Object> error = (Map<String, Object>) k.get("error");
            r.expect(k.get("ignored"), new IgnoredErrors(patterns, null).matches((String) error.get("type"), (String) error.get("message")),
                    "ignored: " + k.get("name"));
        }
    }

    static void person(Map<String, Object> c, Result r) {
        for (Map<String, Object> k : list(c, "ids")) {
            Person got = Person.of(k.get("id") == null ? null : String.valueOf(k.get("id")), null);
            r.expect(k.get("expected"), got == null ? null : got.id, "id: " + k.get("name"));
        }
        for (Map<String, Object> k : list(c, "contexts")) {
            Map<String, Object> traits = (Map<String, Object>) k.get("traits");
            // the device of a request is the server's: here, it is always the app
            if (k.containsKey("request_device") || traits.containsKey("device")) continue;
            Map<String, Object> want = new LinkedHashMap<>((Map<String, Object>) k.get("expected"));
            want.put("device", "app");
            r.expect(want, Person.context(Person.of((String) k.get("id"), traits), "visitor"), "context: " + k.get("name"));
        }
        for (Map<String, Object> k : list(c, "kept")) {
            r.expect(k.get("expected"), Person.of("u1", (Map<String, Object>) k.get("traits")).kept((List<String>) k.get("keep_properties")),
                    "kept: " + k.get("name"));
        }
    }

    static void burst(Map<String, Object> c, Result r) {
        Map<String, Object> byDefault = (Map<String, Object>) c.get("default");
        r.expect(((Number) byDefault.get("max")).intValue(), Burst.MAX, "the burst cap");
        r.expect(((Number) byDefault.get("period_ms")).longValue(), Burst.PERIOD_MS, "the burst period");
        for (Map<String, Object> k : list(c, "cases")) {
            Map<String, Object> limits = (Map<String, Object>) k.get("limits");
            Burst burst = new Burst(((Number) limits.get("max")).intValue(), ((Number) limits.get("period_ms")).longValue());
            List<Object> levels = (List<Object>) k.get("levels");
            List<Object> kept = new ArrayList<>();
            List<Object> summaries = new ArrayList<>();
            List<Object> logs = (List<Object>) k.get("logs");
            Number flushAt = (Number) k.get("flush_at");
            boolean flushed = flushAt == null;
            for (int i = 0; i < logs.size(); i++) {
                long at = ((Number) logs.get(i)).longValue();
                if (!flushed && at > flushAt.longValue()) {
                    flushed = true;
                    summary(summaries, "flush", burst.drain());
                }
                String level = levels == null ? "info" : (String) levels.get(i);
                Burst.Entry entry = burst.admit(at, level.equals("warn") || level.equals("error"));
                summary(summaries, (long) i, entry.dropped);
                if (entry.keep) kept.add((long) i);
            }
            if (!flushed) summary(summaries, "flush", burst.drain());
            r.expect(k.get("kept"), kept, "burst: " + k.get("name"));
            r.expect(k.get("summaries"), summaries, "burst, what it says: " + k.get("name"));
        }
    }

    private static void summary(List<Object> out, Object before, int dropped) {
        if (dropped == 0) return;
        Map<String, Object> s = new LinkedHashMap<>();
        s.put("before", before);
        s.put("dropped", (long) dropped);
        out.add(s);
    }
}
