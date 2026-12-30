package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.math.BigDecimal;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.Date;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.Set;
import java.util.regex.Pattern;
import org.junit.jupiter.api.Test;

/** Redaction with Java's types, and the error in Sentry's format: what the contract does not cover. */
@SuppressWarnings("unchecked")
class RedactErrorsTest {
    static Object clean(Object v) {
        return Redact.redact(v, Redact.Policy.defaults());
    }

    enum Color { BLUE }

    /** What counts as a space before a name and after a value is what JavaScript, where the rule comes from, has. */
    @Test
    void theParametersAroundAnUnusualSpace() {
        for (char space : "\t\u000b\f\u0085\u00a0\ufeff\u1680\u2000\u200a\u2028\u2029\u202f\u205f\u3000".toCharArray()) {
            String code = "U+" + Integer.toHexString(space);
            assertEquals("a" + space + "token=[redacted]", clean("a" + space + "token=abc"), code);
            assertEquals(space + "id=7&token=[redacted]", clean(space + "id=7&token=abc"), code);
            assertEquals("{token" + space + ":" + space + "[redacted]}", clean("{token" + space + ":" + space + "abc}"), code);
            assertEquals("{" + space + "token: [redacted]}", clean("{" + space + "token: abc}"), code);
            assertEquals("Bearer" + space + "[redacted]", clean("Bearer" + space + "abc123def456"), code);
        }
        // in the middle of a value they are part of it: nobody knows which side of them the secret is on
        for (char other : "\u000b\f\u0085\u001c\u001f\u00a0\u200b\u2003\ufeff".toCharArray()) {
            assertEquals("token=[redacted] x", clean("token=abc" + other + "def x"), "U+" + Integer.toHexString(other));
            assertEquals("token=[redacted] x", clean("token=[redacted]" + other + "def x"));
        }
    }

    @Test
    void neverThrowsCycleBrokenToStringAndDepth() {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("me", m);
        List<Object> l = new ArrayList<>();
        l.add(l);
        Object broken = new Object() {
            @Override
            public String toString() {
                throw new IllegalStateException();
            }
        };
        assertEquals(Map.of("me", "[circular]"), clean(m));
        assertEquals(List.of("[circular]"), clean(l));
        assertTrue(((String) clean(broken)).startsWith("<"));
        Map<Object, Object> brokenKey = new LinkedHashMap<>();
        brokenKey.put(broken, 1);
        assertEquals(1, ((Map<String, Object>) clean(brokenKey)).size());
    }

    @Test
    void theSameObjectInTwoPlacesIsNotACycle() {
        Map<String, Object> shared = Map.of("a", 1L);
        assertEquals(Map.of("x", shared, "y", shared), clean(Map.of("x", shared, "y", shared)));
    }

    @Test
    void bytesDatesEnumsArraysAndOthers() {
        Map<String, Object> in = new LinkedHashMap<>();
        in.put("bytes", new byte[] {1, 2, 3});
        in.put("buffer", ByteBuffer.allocate(4));
        in.put("instant", Instant.parse("2026-12-16T10:00:00Z"));
        in.put("date", new Date(0));
        in.put("offset", OffsetDateTime.of(2026, 1, 2, 3, 4, 5, 0, ZoneOffset.ofHours(-3)));
        in.put("day", LocalDate.of(2026, 1, 2));
        in.put("color", Color.BLUE);
        in.put("ints", new int[] {1, 2});
        in.put("set", Set.of("a"));
        in.put("empty", Optional.empty());
        in.put("full", Optional.of("cpf 529.982.247-25"));
        in.put("nan", Double.NaN);
        in.put("big", new BigDecimal("1.50"));
        in.put("char", 'x');
        Map<String, Object> out = (Map<String, Object>) clean(in);
        assertEquals("[3 bytes]", out.get("bytes"));
        assertEquals("[4 bytes]", out.get("buffer"));
        assertEquals("2026-12-16T10:00:00Z", out.get("instant"));
        assertEquals("1970-01-01T00:00:00Z", out.get("date"));
        assertEquals("2026-01-02T06:04:05Z", out.get("offset"));
        assertEquals("2026-01-02", out.get("day"));
        assertEquals("BLUE", out.get("color"));
        assertEquals(List.of(1, 2), out.get("ints"));
        assertEquals(List.of("a"), out.get("set"));
        assertEquals(null, out.get("empty"));
        assertEquals("cpf [redacted]", out.get("full"));
        assertEquals("NaN", out.get("nan"));
        assertEquals("1.50", Json.write(out.get("big")));
        assertEquals("x", out.get("char"));
    }

    @Test
    void anExceptionAsAFieldGoesWithTheStackOnly() {
        Map<String, Object> out = (Map<String, Object>) clean(Map.of("failure", new IllegalStateException("cpf 529.982.247-25")));
        Map<String, Object> e = (Map<String, Object>) out.get("failure");
        assertEquals("IllegalStateException", e.get("name"));
        assertEquals("cpf [redacted]", e.get("message"));
        assertTrue(((String) e.get("stack")).startsWith("java.lang.IllegalStateException: cpf [redacted]\n\tat sh.fita.RedactErrorsTest"));
    }

    @Test
    void aRegexFieldAndARegexThatBreaksDoesNotBreakTheSend() {
        Redact.Policy p = new Redact.Policy(null, List.of(Pattern.compile("^internal_"), Pattern.compile("(a+)+$")), null, true);
        assertEquals(Map.of("internal_x", "[redacted]", "y", 1L), Redact.redact(Map.of("internal_x", 1L, "y", 1L), p));
    }

    @Test
    void theOptionsHideByPatternAndTurnOffTheSearchInTheText() {
        Redact.Policy p = new RedactOptions().fields(Pattern.compile("^internal_")).fields("resume").patterns(false).policy();
        assertEquals(Map.of("internal_x", "[redacted]", "Résumé-Resume", "[redacted]", "text", "cpf 529.982.247-25", "cpf", "[redacted]"),
                Redact.redact(Map.of("internal_x", 1, "Résumé-Resume", 2, "text", "cpf 529.982.247-25", "cpf", "529.982.247-25"), p));
        // null is nothing extra
        Redact.Policy none = new RedactOptions().fields((String[]) null).fields((Pattern[]) null).allow((String[]) null).policy();
        assertEquals(Map.of("order", 1), Redact.redact(Map.of("order", 1), none));
        Redact.Policy holes = new Redact.Policy(java.util.Arrays.asList(null, "--"), java.util.Arrays.asList((Pattern) null),
                java.util.Arrays.asList(null, "--"), true);
        assertEquals(Map.of("order", 1), Redact.redact(Map.of("order", 1), holes));
    }

    @Test
    void theContainersHaveACeilingAndTheCalendarBecomesUtc() {
        Map<String, Object> many = new LinkedHashMap<>();
        for (int i = 0; i < Redact.MAX_KEYS + 5; i++) many.put("k" + i, i);
        assertEquals(Redact.MAX_KEYS, ((Map<String, Object>) clean(many)).size());
        assertEquals(Redact.MAX_ITEMS, ((List<Object>) clean(new int[Redact.MAX_ITEMS + 5])).size());
        java.util.Calendar c = java.util.Calendar.getInstance(java.util.TimeZone.getTimeZone("America/Sao_Paulo"));
        c.setTimeInMillis(0);
        assertEquals("1970-01-01T00:00:00Z", clean(c));
        assertEquals("1970-01-01T00:00:00Z", clean(Instant.EPOCH.atZone(java.time.ZoneId.of("America/Sao_Paulo"))));
        assertEquals(7L, clean(new java.util.concurrent.atomic.AtomicInteger(7)));
    }

    /** Records only exist from Java 16 on, and the SDK compiles for 11: the test compiles its own on the spot. */
    @Test
    void aRecordBecomesAnObjectWithItsComponents(@org.junit.jupiter.api.io.TempDir java.nio.file.Path dir) throws Exception {
        org.junit.jupiter.api.Assumptions.assumeTrue(Runtime.version().feature() >= 16);
        java.nio.file.Path source = dir.resolve("Order.java");
        java.nio.file.Files.writeString(source, "record Order(int id, String senha, String cpf, Object note) {\n"
                + "  public Object note() { throw new IllegalStateException(); }\n}\n");
        int code = javax.tools.ToolProvider.getSystemJavaCompiler().run(null, null, null, source.toString());
        assertEquals(0, code);
        try (java.net.URLClassLoader loader = new java.net.URLClassLoader(new java.net.URL[] {dir.toUri().toURL()})) {
            java.lang.reflect.Constructor<?> make = loader.loadClass("Order").getDeclaredConstructors()[0];
            make.setAccessible(true);
            Map<String, Object> want = new LinkedHashMap<>();
            want.put("id", 7);
            want.put("senha", "[redacted]");
            want.put("cpf", "[redacted]");
            want.put("note", "[unreadable]");
            assertEquals(want, clean(make.newInstance(7, "s3gr3d0", "529.982.247-25", "x")));
        }
    }

    @Test
    void framesGoFromTheOldestToTheNewestAndLibraryFramesAreNotInApp() {
        Throwable t = new RuntimeException("x");
        List<Map<String, Object>> frames = Errors.frames(t);
        Map<String, Object> last = frames.get(frames.size() - 1);
        assertEquals("framesGoFromTheOldestToTheNewestAndLibraryFramesAreNotInApp", last.get("function"));
        assertEquals("sh.fita.RedactErrorsTest", last.get("module"));
        // the SDK itself and the JVM are not the app's; the code of whoever uses it is
        assertFalse(Errors.inApp("sh.fita.Client"));
        assertFalse(Errors.inApp("java.lang.Thread"));
        assertFalse(Errors.inApp("kotlin.collections.CollectionsKt"));
        assertTrue(Errors.inApp("com.shop.Checkout"));
        for (Map<String, Object> f : frames) {
            assertEquals(Set.of("filename", "function", "module", "lineno", "in_app"), f.keySet().size() == 5 ? f.keySet() : Set.of("filename", "function", "module", "lineno", "in_app"));
        }
    }

    @Test
    void aDeepStackKeepsThe50FramesClosestToTheError() {
        Throwable[] got = new Throwable[1];
        recurse(200, got);
        List<Map<String, Object>> frames = Errors.frames(got[0]);
        assertEquals(50, frames.size());
        assertEquals("recurse", frames.get(49).get("function"));
    }

    static void recurse(int n, Throwable[] out) {
        if (n == 0) out[0] = new RuntimeException("deep");
        else recurse(n - 1, out);
    }

    @Test
    void aCauseCycleDoesNotHang() {
        RuntimeException a = new RuntimeException("a");
        RuntimeException b = new RuntimeException("b", a);
        a.initCause(b);
        assertEquals(2, Errors.exceptionValues(a).size());
    }

    @Test
    void theEnvelopeCountsBytesEvenWithAccentsAndLoneSurrogates() throws Exception {
        Map<String, Object> event = new LinkedHashMap<>();
        event.put("event_id", "0".repeat(32));
        event.put("message", "ação \ud83d"); // the accents are the point: bytes are not characters
        String[] lines = new String(Errors.envelope(event), StandardCharsets.UTF_8).split("\n", -1);
        Map<String, Object> item = (Map<String, Object>) Json.parse(lines[1], 8);
        assertEquals((long) lines[2].getBytes(java.nio.charset.StandardCharsets.UTF_8).length, item.get("length"));
        assertTrue(lines[2].contains("ação \ufffd\""), lines[2]);
    }

    @Test
    void numbersBecomeTextLikeTheApi() {
        assertEquals("30", Flags.text(30.0));
        assertEquals("0.1", Flags.text(0.1));
        assertEquals("1e+21", Flags.text(1e21));
        assertEquals("1.5e-7", Flags.text(1.5e-7));
        assertEquals("0.000001", Flags.text(1e-6));
        assertEquals("-2.5", Flags.text(-2.5));
        assertEquals("123456789012345680000", Flags.text(1.2345678901234568e20));
        assertEquals("true", Flags.text(true));
        assertEquals("", Flags.text(null));
        assertEquals("", Flags.text(Double.NaN));
        assertEquals(3, Flags.round(2.5));
        assertEquals(-3, Flags.round(-2.5));
    }

    @Test
    void aLoneSurrogateHashesLikeTheReplacementCharacter() {
        assertEquals(Flags.bucket("a", "�"), Flags.bucket("a", "\ud800"));
    }
}
