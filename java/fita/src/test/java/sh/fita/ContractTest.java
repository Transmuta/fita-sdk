package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.regex.Pattern;
import org.junit.jupiter.api.Test;

/** The contract shared by every SDK: read from the files in {@code contract/}, and not from a copy. */
@SuppressWarnings("unchecked")
class ContractTest {
    static Map<String, Object> load(String name) throws Exception {
        Path dir = Paths.get(System.getProperty("fita.contract", "../../contract"));
        byte[] bytes = Files.readAllBytes(dir.resolve(name));
        return (Map<String, Object>) Json.parse(bytes, 16 * 1024 * 1024, 64);
    }

    static List<Map<String, Object>> list(Map<String, Object> m, String key) {
        return (List<Map<String, Object>>) m.get(key);
    }

    @Test
    void flags() throws Exception {
        Map<String, Object> c = load("flags.json");
        int n = 0;
        for (Map<String, Object> b : list(c, "buckets")) {
            assertEquals(((Number) b.get("bucket")).intValue(), Flags.bucket((String) b.get("key"), (String) b.get("id")),
                    "bucket of " + b);
            n++;
        }
        for (Map<String, Object> k : list(c, "cases")) {
            Map<String, String> got = Flags.evaluate((Map<String, Object>) k.get("flag"), (Map<String, Object>) k.get("context"));
            Map<String, Object> want = (Map<String, Object>) k.get("expected");
            assertEquals(want.get("variant"), got.get("variant"), (String) k.get("name"));
            assertEquals(want.get("value"), got.get("value"), (String) k.get("name"));
            n++;
        }
        assertTrue(n > 50);
    }

    @Test
    void redactText() throws Exception {
        Map<String, Object> c = load("redact.json");
        assertEquals(Redact.REDACTED, c.get("redacted"));
        for (Map<String, Object> k : list(c, "text")) {
            assertEquals(k.get("expected"), Redact.redactText((String) k.get("input"), new Redact.Policy(null, null, null, Boolean.TRUE.equals(k.get("patterns")))),
                    (String) k.get("name"));
        }
        for (Map<String, Object> k : v2(c, "text", 5)) {
            assertEquals(k.get("expected"), Redact.redactText((String) k.get("input"), policy((Map<String, Object>) k.getOrDefault("options", Map.of()))),
                    (String) k.get("name"));
        }
    }

    /** The cases of version 2 of the rule. */
    private static List<Map<String, Object>> v2(Map<String, Object> c, String key, int atLeast) {
        List<Map<String, Object>> cases = list((Map<String, Object>) c.get("v2"), key);
        assertTrue(cases.size() >= atLeast);
        return cases;
    }

    @Test
    void redactCost() throws Exception {
        Map<String, Object> c = load("redact.json");
        Growth growth = new Growth(c);
        List<Map<String, Object>> cases = new ArrayList<>(list(c, "cost"));
        cases.addAll(list(c, "objects_cost"));
        assertTrue(cases.size() >= 20);
        for (Map<String, Object> k : cases) {
            String name = (String) k.get("name");
            assertEquals(Growth.join(k.get("expected")), Redact.redactText(Growth.join(k.get("input")), Redact.Policy.defaults()), name);
            growth.check(name, k.get("input"), text -> Redact.redactText(text, Redact.Policy.defaults()));
        }
    }

    /** The spaces are written out in each language, whose own {@code \\s} may have others. */
    @Test
    void spaces() throws Exception {
        Set<Character> spaces = new HashSet<>();
        for (Object space : (List<Object>) ((Map<String, Object>) load("redact.json").get("v2")).get("spaces")) spaces.add((char) Integer.parseInt((String) space, 16));
        Pattern inside = Pattern.compile("[" + Redact.SPACES + "]");
        for (int c = 0; c <= Character.MAX_VALUE; c++) {
            assertEquals(spaces.contains((char) c), ObjectText.isSpace((char) c), Integer.toHexString(c));
            assertEquals(spaces.contains((char) c), inside.matcher(String.valueOf((char) c)).matches(), Integer.toHexString(c));
        }
    }

    @Test
    void redactFields() throws Exception {
        Map<String, Object> c = load("redact.json");
        List<Object> replaced = (List<Object>) ((Map<String, Object>) c.get("v2")).get("replaces");
        List<Map<String, Object>> cases = new ArrayList<>(list(c, "fields"));
        assertTrue(cases.removeIf(k -> replaced.contains(k.get("name"))));
        cases.addAll(v2(c, "fields", 5));
        for (Map<String, Object> k : cases) {
            Redact.Policy policy = policy((Map<String, Object>) k.get("options"));
            assertEquals(k.get("expected"), Redact.redact(k.get("input"), policy), (String) k.get("name"));
            if (k.get("released") != null) assertEquals(k.get("released"), policy.released, (String) k.get("name"));
        }
    }

    private static Redact.Policy policy(Map<String, Object> o) {
        List<String> fields = new ArrayList<>();
        List<Pattern> expressions = new ArrayList<>();
        for (Object f : (List<Object>) o.getOrDefault("fields", new ArrayList<>())) {
            if (f instanceof String) fields.add((String) f);
            else expressions.add(Pattern.compile((String) ((Map<String, Object>) f).get("regex")));
        }
        return new Redact.Policy(fields, expressions,
                (List<String>) o.getOrDefault("allow", new ArrayList<>()), !Boolean.FALSE.equals(o.get("patterns")));
    }

    /** An object turned into text, from the whole text, and again on the already redacted one. */
    @Test
    void redactObjects() throws Exception {
        Map<String, Object> c = load("redact.json");
        List<Map<String, Object>> cases = new ArrayList<>(list(c, "objects"));
        assertTrue(cases.size() >= 46);
        assertTrue(cases.removeIf(k -> ((List<Object>) ((Map<String, Object>) c.get("v2")).get("replaces")).contains(k.get("name"))));
        cases.addAll(v2(c, "objects", 4));
        for (Map<String, Object> k : cases) {
            Redact.Policy policy = policy((Map<String, Object>) k.getOrDefault("options", Map.of()));
            String clean = Redact.redactText((String) k.get("input"), policy);
            assertEquals(k.get("expected"), clean, (String) k.get("name"));
            assertEquals(clean, Redact.redactText(clean, policy), "again: " + k.get("name"));
        }
    }

    @Test
    void redactLimits() throws Exception {
        Map<String, Object> c = load("redact.json");
        for (Map<String, Object> k : list(c, "limits")) {
            assertEquals(k.get("expected"), Redact.redact(k.get("input"), Redact.Policy.defaults()), (String) k.get("name"));
        }
    }

    @Test
    void redactIds() throws Exception {
        Map<String, Object> c = load("redact.json");
        List<Map<String, Object>> cases = list(c, "ids");
        assertTrue(cases.size() >= 5);
        for (Map<String, Object> k : cases) {
            assertEquals(k.get("expected"), Redact.redactItem(k.get("type"), (Map<String, Object>) k.get("input"), Redact.Policy.defaults()),
                    (String) k.get("name"));
        }
    }

    @Test
    void keys() throws Exception {
        Map<String, Object> c = load("keys.json");
        for (Map<String, Object> k : list(c, "keys")) {
            Keys.Key got = Keys.parseKey((String) k.get("input"));
            Map<String, Object> want = (Map<String, Object>) k.get("expected");
            if (Boolean.TRUE.equals(want.get("error"))) {
                assertFalse(got.ok(), "rejects " + k.get("input"));
            } else {
                assertTrue(got.ok(), "accepts " + k.get("input"));
                assertEquals(want.get("value"), got.reveal());
                assertEquals(want.get("region"), got.region);
                assertEquals(want.get("kind"), got.kind);
            }
        }
        for (Map<String, Object> h : list(c, "hosts")) {
            Object want = h.get("expected");
            if (want == null) assertNull(Keys.safeHost((String) h.get("input")), "rejects " + h.get("input"));
            else assertEquals(want, Keys.safeHost((String) h.get("input")), "accepts " + h.get("input"));
        }
        for (Map<String, Object> r : list(c, "regions")) {
            assertEquals(r.get("expected"), Keys.regionHost((String) r.get("region")));
        }
    }

    // the chain as the app sees it (the error first, then its cause), built with getCause
    static Throwable chain(List<Map<String, Object>> links) {
        Throwable cause = null;
        for (int i = links.size() - 1; i >= 0; i--) {
            String value = (String) links.get(i).get("value");
            cause = new Named((String) links.get(i).get("type"), value, cause);
        }
        return cause;
    }

    /** An error with the type name the case asks for. */
    static final class Named extends RuntimeException {
        private static final long serialVersionUID = 1L;
        final String type;

        Named(String type, String message, Throwable cause) {
            super(message, cause);
            this.type = type;
        }
    }

    @Test
    void errorChains() throws Exception {
        Map<String, Object> c = load("errors.json");
        for (Map<String, Object> k : list(c, "chains")) {
            List<Map<String, Object>> got = Errors.exceptionValues(chain((List<Map<String, Object>>) k.get("chain")));
            List<Map<String, Object>> want = (List<Map<String, Object>>) k.get("expected");
            assertEquals(want.size(), got.size(), (String) k.get("name"));
            for (int i = 0; i < want.size(); i++) {
                // the type, in Java, is the class's; what the contract checks is the order, by the message
                assertEquals(want.get(i).get("value"), got.get(i).get("value"), (String) k.get("name"));
            }
        }
    }

    /** The text as Java stores it, in UTF-16 units: the halves do not fit in a JSON. */
    static String utf16(Object units) {
        StringBuilder out = new StringBuilder();
        for (Object n : (List<Object>) units) out.append((char) ((Number) n).intValue());
        return out.toString();
    }

    @Test
    void theCutNeverLeavesHalfACharacter() throws Exception {
        int n = 0;
        for (Map<String, Object> k : list(load("text.json"), "cut")) {
            if (!"utf16".equals(k.get("units"))) continue;
            assertEquals(k.get("expected"), Text.cut((String) k.get("text"), ((Number) k.get("max")).intValue()), (String) k.get("name"));
            n++;
        }
        assertTrue(n >= 6);
    }

    @Test
    void theBrokenTextOfTheAppGoesOutWhole() throws Exception {
        int n = 0;
        for (Map<String, Object> k : list(load("text.json"), "broken")) {
            if (k.get("utf16") == null) continue;
            String text = utf16(k.get("utf16"));
            Object want = k.get("expected");
            byte[] json = Json.writeBytes(Map.of("message", text, "fields", Map.of(text, List.of(text))));
            assertEquals(Map.of("message", want, "fields", Map.of(want, List.of(want))), Json.parse(json, 10_000, 8), (String) k.get("name"));
            n++;
        }
        assertTrue(n >= 8);
    }

    @Test
    void envelopeLength() throws Exception {
        Map<String, Object> c = load("errors.json");
        for (Map<String, Object> k : list(c, "envelopes")) {
            Map<String, Object> event = (Map<String, Object>) k.get("event");
            byte[] env = Errors.envelope(event);
            String[] lines = new String(env, StandardCharsets.UTF_8).split("\n", -1);
            Map<String, Object> item = (Map<String, Object>) Json.parse(lines[1], 8);
            assertEquals(((Number) k.get("expected_length")).intValue(), ((Number) item.get("length")).intValue());
            assertEquals(((Number) k.get("expected_length")).intValue(), Json.writeBytes(event).length);
            assertEquals("", lines[3]);
        }
    }
}
