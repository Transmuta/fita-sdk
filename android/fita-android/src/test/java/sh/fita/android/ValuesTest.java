package sh.fita.android;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static sh.fita.android.ClientTest.map;

import java.math.BigDecimal;
import java.math.BigInteger;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.Calendar;
import java.util.Collections;
import java.util.Date;
import java.util.List;
import java.util.TimeZone;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;
import java.util.regex.Pattern;
import org.junit.jupiter.api.Test;

/** Each type of value the app may pass, from the object to the JSON, and the reader of what comes from the network. */
class ValuesTest {
    enum Gateway { PIX }

    static Object clean(Object value) {
        return Redact.redact(value, Redact.Policy.defaults());
    }

    static String json(Object value) {
        return Json.write(value);
    }

    @Test
    void eachAppTypeBecomesAJsonValue() {
        Calendar calendar = Calendar.getInstance(TimeZone.getTimeZone("America/Sao_Paulo"));
        calendar.setTimeInMillis(0);
        assertEquals("1970-01-01T00:00:00.000Z", clean(new Date(0)));
        assertEquals("1970-01-01T00:00:00.000Z", clean(calendar));
        assertEquals("[3 bytes]", clean(new byte[3]));
        assertEquals("[2 bytes]", clean(ByteBuffer.wrap(new byte[2])));
        assertEquals("PIX", clean(Gateway.PIX));
        assertEquals(7L, clean(new AtomicInteger(7)));
        assertEquals(7L, clean(new AtomicLong(7)));
        assertEquals("NaN", clean(Double.NaN));
        assertEquals(1.5, clean(1.5f));
        assertEquals("x", clean('x'));
        assertEquals(Arrays.asList(1, 2), clean(new int[] {1, 2}));
        assertEquals(Arrays.asList("a", null, "[redacted]"), clean(new Object[] {"a", null, "529.982.247-25"}));
        assertEquals(new BigInteger("12345678901234567890"), clean(new BigInteger("12345678901234567890")));
        assertEquals("[redacted]", ((List<?>) clean(new StringBuilder[] {new StringBuilder("token=abc")})).get(0).toString().substring(6));
    }

    @Test
    void theNameTheAppAsksForIsHiddenAndABrokenExpressionDoesNotTakeItDown() {
        RedactOptions o = new RedactOptions().fields("internal").fields((String[]) null).fields(Pattern.compile("^x-")).allow("cpf").patterns(false);
        assertEquals(map("cpf", "529.982.247-25", "internal", "[redacted]", "x-id", "[redacted]", "t", "529.982.247-25"),
                Redact.redact(map("cpf", "529.982.247-25", "internal", 1, "x-id", 2, "t", "529.982.247-25"), o.policy()));
        // an expression that overflows the stack on a long name hides nothing, and does not stop the sending
        RedactOptions deep = new RedactOptions().fields(Pattern.compile("(a|b)*c"));
        String name = "ab".repeat(50_000);
        assertEquals(1, ((java.util.Map<?, ?>) Redact.redact(map(name, 1), deep.policy())).values().iterator().next());
    }

    @Test
    void theWriterProducesValidJson() {
        assertEquals("{\"a\":[1,2.0,1.5,true,null,1.0E20],\"b\":{}}", json(map("a", Arrays.asList(1, 2.0, 1.5, true, null, 1e20), "b", map())));
        assertEquals("[null,null]", json(Arrays.asList(Double.NaN, Double.POSITIVE_INFINITY)));
        assertEquals("[1.10,12345678901234567890]", json(Arrays.asList(new BigDecimal("1.10"), new BigInteger("12345678901234567890"))));
        assertEquals("[7.0]", json(Collections.singletonList(new Number() {
            private static final long serialVersionUID = 1L;

            @Override
            public int intValue() {
                return 7;
            }

            @Override
            public long longValue() {
                return 7;
            }

            @Override
            public float floatValue() {
                return 7;
            }

            @Override
            public double doubleValue() {
                return 7;
            }
        })));
        assertEquals("[[1,2],\"PIX\"]", json(Arrays.asList(new int[] {1, 2}, Gateway.PIX)));
        assertEquals("\"\\\"\\\\\\n\\r\\t\\b\\f\\u0001é🙂\"", json("\"\\\n\r\t\b\f\u0001é🙂"));
        Object deep = "end";
        for (int i = 0; i < 100; i++) deep = Collections.singletonList(deep);
        assertEquals("[".repeat(65) + "null" + "]".repeat(65), json(deep));
    }

    @Test
    void theReaderAcceptsJsonAndNothingElse() throws Exception {
        assertEquals(map("a", Arrays.asList(1L, -2.5, 1e3, true, false, null), "b", "\"\\/\b\f\n\r\té"),
                Json.parse("\uFEFF {\"a\" : [1, -2.5, 1e3, true, false, null ], \"b\":\"\\\"\\\\\\/\\b\\f\\n\\r\\t\\u00e9\"} ", 4));
        assertEquals(map(), Json.parse("{ }", 4));
        assertEquals(Collections.emptyList(), Json.parse("[ ]", 4));
        assertEquals(1234567890123456789.0, Json.parse("1234567890123456789", 4), "past 18 digits, a double");
        for (String bad : new String[] {"", " ", "{", "{\"a\"", "{\"a\":", "{\"a\":1", "{\"a\":1,}", "{a:1}", "{\"a\":1,\"a\":2}", "[1", "[1,]", "[1 2]",
            "\"", "\"\\", "\"\\x\"", "\"\\u12\"", "\"\\u12g4\"", "\"\n\"", "'a'", "tru", "nul", "-", "01", "1.", "1e", "1e999", "+1", "1 2",
            "[[[[[1]]]]]", "{\"a\":{\"a\":{\"a\":{\"a\":{}}}}}", "9".repeat(500)}) {
            assertThrows(Json.ParseException.class, () -> Json.parse(bad, 4), bad);
        }
        assertThrows(Json.ParseException.class, () -> Json.parse((String) null, 4));
        assertThrows(Json.ParseException.class, () -> Json.parse(null, 10, 4));
        assertThrows(Json.ParseException.class, () -> Json.parse("[1,2,3]".getBytes(StandardCharsets.UTF_8), 3, 4));
        assertThrows(Json.ParseException.class, () -> Json.parse(new byte[] {'"', (byte) 0xC3, '"'}, 10, 4));
        assertNull(Json.parseOrNull("{\"env\""));
        assertNull(Json.parseOrNull(null));
    }

    @Test
    void aMalformedHostIsNoGood() {
        for (String bad : new String[] {null, "", " ", "https://a b.com", "https://shop.com/x y", "https://", "https:shop", "ftp://shop.com",
            "https://[::2]", "https://shop_x.com:99999999999", "https://a..b\u0000", "https://shop.com?", "https://me@example.com"}) {
            assertNull(Keys.safeHost(bad), bad);
        }
    }
}
