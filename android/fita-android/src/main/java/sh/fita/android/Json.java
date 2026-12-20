package sh.fita.android;

import java.lang.reflect.Array;
import java.math.BigDecimal;
import java.math.BigInteger;
import java.nio.ByteBuffer;
import java.nio.CharBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * The SDK's JSON. Android's {@code org.json} is no good for reading a network response: it accepts what is not
 * JSON (single quotes, unquoted text, comments), has no cap on size or on depth, and in the JVM tests it is
 * only a stub of the framework.
 *
 * <p>The writer produces compact JSON, like {@code JSON.stringify}: no spaces, accents and emoji in UTF-8, and
 * a lone half of a pair becomes U+FFFD (Fita would reject the whole request).
 *
 * <p>The reader is strict (RFC 8259) and distrustful, because it reads a response from the network: it has a
 * cap on bytes and on depth, and rejects invalid UTF-8, duplicate keys, numbers out of format or too large,
 * control characters inside text and anything after the value. It never uses {@code BigInteger} on a number
 * that came from outside (its time grows with the square of the digits).
 */
final class Json {
    private Json() {}

    /** The JSON is no good. */
    static final class ParseException extends Exception {
        private static final long serialVersionUID = 1L;

        ParseException(String message) {
            super(message);
        }
    }

    private static final int MAX_WRITE_DEPTH = 64;
    private static final int MAX_NUMBER = 400;

    /** {@code Double.isFinite}, which on Android only exists from API 24 on. */
    static boolean finite(double d) {
        return !Double.isNaN(d) && !Double.isInfinite(d);
    }

    // ----- the writer -----

    static String write(Object value) {
        StringBuilder out = new StringBuilder(128);
        write(out, value, 0);
        return out.toString();
    }

    static byte[] writeBytes(Object value) {
        return write(value).getBytes(StandardCharsets.UTF_8);
    }

    private static void write(StringBuilder out, Object value, int depth) {
        if (value == null || depth > MAX_WRITE_DEPTH) {
            out.append("null");
        } else if (value instanceof CharSequence) {
            string(out, value.toString());
        } else if (value instanceof Boolean) {
            out.append(((Boolean) value).booleanValue() ? "true" : "false");
        } else if (value instanceof Double || value instanceof Float) {
            double d = ((Number) value).doubleValue();
            if (finite(d)) {
                out.append(d == Math.rint(d) && Math.abs(d) < 1e15 ? Long.toString((long) d) + ".0" : Double.toString(d));
            } else {
                out.append("null");
            }
        } else if (value instanceof Long || value instanceof Integer || value instanceof Short
                || value instanceof Byte || value instanceof BigInteger) {
            out.append(value.toString());
        } else if (value instanceof BigDecimal) {
            out.append(((BigDecimal) value).toString());
        } else if (value instanceof Number) {
            double d = ((Number) value).doubleValue();
            out.append(finite(d) ? Double.toString(d) : "null");
        } else if (value instanceof Map) {
            out.append('{');
            boolean first = true;
            for (Map.Entry<?, ?> e : ((Map<?, ?>) value).entrySet()) {
                if (!first) out.append(',');
                first = false;
                string(out, String.valueOf(e.getKey()));
                out.append(':');
                write(out, e.getValue(), depth + 1);
            }
            out.append('}');
        } else if (value instanceof Iterable) {
            out.append('[');
            boolean first = true;
            for (Object item : (Iterable<?>) value) {
                if (!first) out.append(',');
                first = false;
                write(out, item, depth + 1);
            }
            out.append(']');
        } else if (value.getClass().isArray()) {
            out.append('[');
            int n = Array.getLength(value);
            for (int i = 0; i < n; i++) {
                if (i > 0) out.append(',');
                write(out, Array.get(value, i), depth + 1);
            }
            out.append(']');
        } else {
            string(out, String.valueOf(value));
        }
    }

    private static final char[] HEX = "0123456789abcdef".toCharArray();

    private static void string(StringBuilder out, String s) {
        out.append('"');
        int n = s.length();
        for (int i = 0; i < n; i++) {
            char c = s.charAt(i);
            switch (c) {
                case '"':
                    out.append("\\\"");
                    break;
                case '\\':
                    out.append("\\\\");
                    break;
                case '\n':
                    out.append("\\n");
                    break;
                case '\r':
                    out.append("\\r");
                    break;
                case '\t':
                    out.append("\\t");
                    break;
                case '\b':
                    out.append("\\b");
                    break;
                case '\f':
                    out.append("\\f");
                    break;
                default:
                    if (c < 0x20) {
                        unicode(out, c);
                    } else if (Character.isHighSurrogate(c) && i + 1 < n && Character.isLowSurrogate(s.charAt(i + 1))) {
                        out.append(c).append(s.charAt(++i));
                    } else if (Character.isSurrogate(c)) {
                        // half an emoji, which the app cut: alone in the JSON, it would make Fita reject the
                        // whole request
                        out.append('\uFFFD');
                    } else {
                        out.append(c);
                    }
            }
        }
        out.append('"');
    }

    private static void unicode(StringBuilder out, char c) {
        out.append("\\u").append(HEX[(c >> 12) & 15]).append(HEX[(c >> 8) & 15]).append(HEX[(c >> 4) & 15]).append(HEX[c & 15]);
    }

    // ----- the reader -----

    /** Reads bytes in UTF-8, with a cap on size and on depth. */
    static Object parse(byte[] utf8, int maxBytes, int maxDepth) throws ParseException {
        if (utf8 == null) throw new ParseException("empty");
        if (utf8.length > maxBytes) throw new ParseException("too large");
        String text;
        try {
            CharBuffer chars = StandardCharsets.UTF_8.newDecoder()
                    .onMalformedInput(CodingErrorAction.REPORT)
                    .onUnmappableCharacter(CodingErrorAction.REPORT)
                    .decode(ByteBuffer.wrap(utf8));
            text = chars.toString();
        } catch (CharacterCodingException e) {
            throw new ParseException("invalid UTF-8");
        }
        return parse(text, maxDepth);
    }

    /** Reads text, with a cap on depth. */
    static Object parse(String text, int maxDepth) throws ParseException {
        if (text == null) throw new ParseException("empty");
        Reader r = new Reader(text, maxDepth);
        // the BOM is not JSON, but some servers start with it
        if (r.pos < text.length() && text.charAt(r.pos) == '\uFEFF') r.pos++;
        r.space();
        Object value = r.value(0);
        r.space();
        if (r.pos != text.length()) throw new ParseException("text left over after the value");
        return value;
    }

    /** Reads what the SDK itself saved on the device; {@code null} if there is no text, or if it got corrupted. */
    static Object parseOrNull(String text) {
        try {
            return parse(text, 16);
        } catch (ParseException | RuntimeException e) {
            return null;
        }
    }

    private static final class Reader {
        final String s;
        final int maxDepth;
        int pos;

        Reader(String s, int maxDepth) {
            this.s = s;
            this.maxDepth = maxDepth;
        }

        void space() {
            while (pos < s.length()) {
                char c = s.charAt(pos);
                if (c == ' ' || c == '\t' || c == '\n' || c == '\r') pos++;
                else break;
            }
        }

        ParseException fail(String what) {
            return new ParseException(what + " at position " + pos);
        }

        Object value(int depth) throws ParseException {
            if (pos >= s.length()) throw fail("unexpected end");
            char c = s.charAt(pos);
            switch (c) {
                case '{':
                    return object(depth + 1);
                case '[':
                    return array(depth + 1);
                case '"':
                    return string();
                case 't':
                    return literal("true", true);
                case 'f':
                    return literal("false", false);
                case 'n':
                    return literal("null", null);
                default:
                    if (c == '-' || (c >= '0' && c <= '9')) return number();
                    throw fail("unexpected character");
            }
        }

        Object literal(String word, Object result) throws ParseException {
            if (!s.startsWith(word, pos)) throw fail("invalid value");
            pos += word.length();
            return result;
        }

        Map<String, Object> object(int depth) throws ParseException {
            if (depth > maxDepth) throw fail("too deep");
            pos++;
            Map<String, Object> out = new LinkedHashMap<>();
            space();
            if (pos < s.length() && s.charAt(pos) == '}') {
                pos++;
                return out;
            }
            while (true) {
                space();
                if (pos >= s.length() || s.charAt(pos) != '"') throw fail("expected a key");
                String key = string();
                space();
                if (pos >= s.length() || s.charAt(pos) != ':') throw fail("expected ':'");
                pos++;
                space();
                Object v = value(depth);
                if (out.containsKey(key)) throw fail("duplicate key");
                out.put(key, v);
                space();
                if (pos >= s.length()) throw fail("unterminated object");
                char c = s.charAt(pos++);
                if (c == '}') return out;
                if (c != ',') throw fail("expected ',' or '}'");
            }
        }

        List<Object> array(int depth) throws ParseException {
            if (depth > maxDepth) throw fail("too deep");
            pos++;
            List<Object> out = new ArrayList<>();
            space();
            if (pos < s.length() && s.charAt(pos) == ']') {
                pos++;
                return out;
            }
            while (true) {
                space();
                out.add(value(depth));
                space();
                if (pos >= s.length()) throw fail("unterminated list");
                char c = s.charAt(pos++);
                if (c == ']') return out;
                if (c != ',') throw fail("expected ',' or ']'");
            }
        }

        String string() throws ParseException {
            pos++; // the quote
            StringBuilder out = null;
            int start = pos;
            while (true) {
                if (pos >= s.length()) throw fail("unterminated text");
                char c = s.charAt(pos);
                if (c == '"') {
                    String result = out == null ? s.substring(start, pos) : out.append(s, start, pos).toString();
                    pos++;
                    return result;
                }
                if (c < 0x20) throw fail("control character in text");
                if (c != '\\') {
                    pos++;
                    continue;
                }
                if (out == null) out = new StringBuilder();
                out.append(s, start, pos);
                pos++;
                if (pos >= s.length()) throw fail("unterminated escape");
                char e = s.charAt(pos++);
                switch (e) {
                    case '"':
                        out.append('"');
                        break;
                    case '\\':
                        out.append('\\');
                        break;
                    case '/':
                        out.append('/');
                        break;
                    case 'b':
                        out.append('\b');
                        break;
                    case 'f':
                        out.append('\f');
                        break;
                    case 'n':
                        out.append('\n');
                        break;
                    case 'r':
                        out.append('\r');
                        break;
                    case 't':
                        out.append('\t');
                        break;
                    case 'u':
                        if (pos + 4 > s.length()) throw fail("incomplete \\u escape");
                        int code = 0;
                        for (int i = 0; i < 4; i++) {
                            int d = Character.digit(s.charAt(pos + i), 16);
                            if (d < 0 || s.charAt(pos + i) > 'f') throw fail("invalid \\u escape");
                            code = code * 16 + d;
                        }
                        pos += 4;
                        out.append((char) code);
                        break;
                    default:
                        throw fail("invalid escape");
                }
                start = pos;
            }
        }

        Object number() throws ParseException {
            int start = pos;
            if (s.charAt(pos) == '-') pos++;
            if (pos >= s.length()) throw fail("invalid number");
            if (s.charAt(pos) == '0') {
                pos++;
            } else if (s.charAt(pos) >= '1' && s.charAt(pos) <= '9') {
                while (pos < s.length() && isDigit(s.charAt(pos))) pos++;
            } else {
                throw fail("invalid number");
            }
            boolean integer = true;
            if (pos < s.length() && s.charAt(pos) == '.') {
                integer = false;
                pos++;
                if (pos >= s.length() || !isDigit(s.charAt(pos))) throw fail("invalid number");
                while (pos < s.length() && isDigit(s.charAt(pos))) pos++;
            }
            if (pos < s.length() && (s.charAt(pos) == 'e' || s.charAt(pos) == 'E')) {
                integer = false;
                pos++;
                if (pos < s.length() && (s.charAt(pos) == '+' || s.charAt(pos) == '-')) pos++;
                if (pos >= s.length() || !isDigit(s.charAt(pos))) throw fail("invalid number");
                while (pos < s.length() && isDigit(s.charAt(pos))) pos++;
            }
            if (pos - start > MAX_NUMBER) throw fail("number too long");
            String lexeme = s.substring(start, pos);
            int digits = lexeme.startsWith("-") ? lexeme.length() - 1 : lexeme.length();
            if (integer && digits <= 18) return Long.parseLong(lexeme);
            double d = Double.parseDouble(lexeme);
            if (!finite(d)) throw fail("number out of range");
            return d;
        }

        private static boolean isDigit(char c) {
            return c >= '0' && c <= '9';
        }
    }
}
