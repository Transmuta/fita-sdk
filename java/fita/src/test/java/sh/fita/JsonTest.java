package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTimeoutPreemptively;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.Arrays;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

/** The reader reads a response from the network: it has to reject what is not strict JSON, without hanging. */
class JsonTest {
    static Object parse(String s) throws Json.ParseException {
        return Json.parse(s.getBytes(StandardCharsets.UTF_8), 1 << 20, 32);
    }

    @Test
    void readsWhatTheServerSends() throws Exception {
        Object v = parse("{\"flags\":[{\"key\":\"a\",\"on\":true,\"n\":-12,\"p\":12.5,\"e\":1e2,\"x\":null,\"s\":\"a\\u00e7\\n\\\"\"}]}");
        Map<?, ?> flag = (Map<?, ?>) ((List<?>) ((Map<?, ?>) v).get("flags")).get(0);
        assertEquals("a", flag.get("key"));
        assertEquals(Boolean.TRUE, flag.get("on"));
        assertEquals(-12L, flag.get("n"));
        assertEquals(12.5, flag.get("p"));
        assertEquals(100.0, flag.get("e"));
        assertTrue(flag.containsKey("x"));
        assertEquals("aç\n\"", flag.get("s"));
        assertEquals("😀", parse("\"\\ud83d\\ude00\""));
        assertEquals(List.of(), parse(" [ ] "));
        assertEquals(Map.of(), parse("\uFEFF{}"));
    }

    @Test
    void refusesWhatIsNotStrictJson() {
        String[] bad = {
            "", " ", "{", "}", "[1,]", "[,1]", "{\"a\":1,}", "{a:1}", "{'a':1}", "[01]", "[1.]", "[.5]", "[-]",
            "[+1]", "[1e]", "[NaN]", "[Infinity]", "[1e999]", "[tru]", "[nul]", "\"a", "\"\\x\"", "\"\\u12\"",
            "\"\\u12g4\"", "\"\\u１２３４\"", "\"a\tb\"", "\"a\nb\"", "{} {}", "[1] x", "{\"a\":1 \"b\":2}",
            "{\"a\":1,\"a\":2}", "[1 2]", "//x\n1", "/*x*/1", "[\u00a01]",
        };
        for (String s : bad) assertThrows(Json.ParseException.class, () -> parse(s), "accepted: " + s);
    }

    @Test
    void refusesInvalidUtf8() {
        byte[] overlong = {'"', (byte) 0xC0, (byte) 0xAF, '"'};
        byte[] lone = {'"', (byte) 0xED, (byte) 0xA0, (byte) 0x80, '"'};
        byte[] cut = {'"', (byte) 0xE2, (byte) 0x82, '"'};
        for (byte[] b : Arrays.asList(overlong, lone, cut)) {
            assertThrows(Json.ParseException.class, () -> Json.parse(b, 100, 8));
        }
    }

    @Test
    void hasACeilingOfBytesAndDepth() throws Exception {
        assertThrows(Json.ParseException.class, () -> Json.parse("[1,2,3]".getBytes(StandardCharsets.UTF_8), 6, 8));
        assertEquals(List.of(1L, 2L, 3L), Json.parse("[1,2,3]".getBytes(StandardCharsets.UTF_8), 7, 8));
        String deep = "[".repeat(33) + "]".repeat(33);
        assertThrows(Json.ParseException.class, () -> parse(deep));
        String ok = "[".repeat(32) + "]".repeat(32);
        parse(ok);
        // real depth does not blow the stack: it stops at the cap first
        String bomb = "{\"a\":".repeat(200_000);
        assertThrows(Json.ParseException.class, () -> parse(bomb));
        assertThrows(Json.ParseException.class, () -> parse("[".repeat(500_000)));
    }

    @Test
    void hugeNumbersDoNotTakeQuadraticTime() {
        // a BigInteger with 300 thousand digits would take seconds; here it is rejected right away
        String digits = "9".repeat(300_000);
        assertTimeoutPreemptively(Duration.ofSeconds(2), () -> {
            assertThrows(Json.ParseException.class, () -> parse("[" + digits + "]"));
            assertThrows(Json.ParseException.class, () -> parse("[1e" + digits + "]"));
        });
        assertTimeoutPreemptively(Duration.ofSeconds(2), () -> {
            Object v = parse("[123456789012345678901234567890]");
            assertTrue(((List<?>) v).get(0) instanceof Double);
        });
    }

    // the accented text, here and in the round trip, is on purpose: it goes out in UTF-8, without escapes
    @Test
    void writesCompactJsonLikeTheOthers() {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("s", "ação \"x\"\n\u0001\u2028😀");
        m.put("n", 88231);
        m.put("r", 129.9);
        m.put("i", 100.0);
        m.put("inf", Double.POSITIVE_INFINITY);
        m.put("b", false);
        m.put("z", null);
        m.put("l", List.of(1, "a"));
        m.put("arr", new int[] {1, 2});
        assertEquals("{\"s\":\"ação \\\"x\\\"\\n\\u0001\u2028😀\",\"n\":88231,\"r\":129.9,\"i\":100.0,\"inf\":null,"
                + "\"b\":false,\"z\":null,\"l\":[1,\"a\"],\"arr\":[1,2]}", Json.write(m));
        // a lone half of a pair becomes U+FFFD: escaped, Fita would reject the whole request
        assertEquals("\"a\ufffdb\ufffd\"", Json.write("a\ud83db\ude00"));
    }

    @Test
    void readsAndWritesEveryEscape() throws Exception {
        assertEquals("\"\\/\b\f\n\r\té", Json.parse("\"\\\"\\\\\\/\\b\\f\\n\\r\\t\\u00e9\"", 4));
        assertEquals("\"\\\"\\\\\\n\\r\\t\\b\\f\\u0001\"", Json.write("\"\\\n\r\t\b\f\u0001"));
        assertEquals("[1.5,null,7.0,[1,2]]",
                Json.write(List.of(1.5f, Double.NaN, new java.util.concurrent.atomic.AtomicLong(7), new int[] {1, 2})));
    }

    @Test
    void roundTrip() throws Exception {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("text", "ação 😀 \\ / \u0000");
        m.put("list", List.of(1L, 2.5, true, "x"));
        assertEquals(m, parse(Json.write(m)));
    }
}
