package sh.fita.android;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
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
        keys(load(source, "keys.json"), r);
        errors(load(source, "errors.json"), r);
        text(load(source, "text.json"), r);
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

    // the same text, if it has no half of a character
    private static String fixed(String s) {
        return new String(s.getBytes(StandardCharsets.UTF_8), StandardCharsets.UTF_8);
    }

    static void redact(Map<String, Object> c, Result r) {
        r.expect(c.get("redacted"), Redact.REDACTED, "the redaction text");
        for (Map<String, Object> k : list(c, "text")) {
            r.expect(k.get("expected"), Redact.redactText((String) k.get("input"), new Redact.Policy(null, null, null, Boolean.TRUE.equals(k.get("patterns")))),
                    "text: " + k.get("name"));
        }
        List<Map<String, Object>> objects = list(c, "objects");
        r.expectTrue(objects.size() >= 46, "the cases of an object turned into text");
        for (Map<String, Object> k : objects) {
            Redact.Policy policy = policy((Map<String, Object>) or(k, "options", new LinkedHashMap<String, Object>()));
            String clean = Redact.redactText((String) k.get("input"), policy);
            r.expect(k.get("expected"), clean, "object: " + k.get("name"));
            r.expect(clean, Redact.redactText(clean, policy), "object, again on the redacted text: " + k.get("name"));
        }
        List<Map<String, Object>> cost = new ArrayList<>(list(c, "cost"));
        cost.addAll(list(c, "objects_cost"));
        r.expectTrue(cost.size() >= 20, "the time cases");
        long max = ((Number) c.get("cost_max_ms")).longValue();
        for (Map<String, Object> k : cost) {
            String input = join((List<Object>) k.get("input"));
            String want = join((List<Object>) k.get("expected"));
            long best = Long.MAX_VALUE;
            String got = null;
            for (int i = 0; i < 3 && best > max; i++) {
                long start = System.nanoTime();
                got = Redact.redactText(input, Redact.Policy.defaults());
                best = Math.min(best, (System.nanoTime() - start) / 1_000_000);
            }
            // without the text in the message: it is 33 KB
            r.expectTrue(want.equals(got), "time, the result: " + k.get("name"));
            r.expectTrue(best <= max, "time: " + k.get("name") + " took " + best + " ms, and the cap is " + max);
        }
        for (Map<String, Object> k : list(c, "fields")) {
            Redact.Policy policy = policy((Map<String, Object>) k.get("options"));
            r.expect(k.get("expected"), Redact.redact(k.get("input"), policy), "fields: " + k.get("name"));
            r.expect(k.get("refused"), policy.refused, "refused: " + k.get("name"));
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

    // a text written as repeated pieces: [[text, times], ...]
    private static String join(List<Object> parts) {
        StringBuilder sb = new StringBuilder();
        for (Object p : parts) {
            List<Object> part = (List<Object>) p;
            for (long i = ((Number) part.get(1)).longValue(); i > 0; i--) sb.append((String) part.get(0));
        }
        return sb.toString();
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
}
