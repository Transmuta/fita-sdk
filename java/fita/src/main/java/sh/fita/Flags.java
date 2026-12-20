package sh.fita;

import java.math.BigDecimal;
import java.nio.ByteBuffer;
import java.nio.CharBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CharsetEncoder;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * The evaluation of a flag for a user, the same as Fita's.
 *
 * <p>The cases in {@code contract/flags.json} are computed by the api, and every SDK that decides on the
 * server has to reach the same answer. When changing any line here, run the contract.
 *
 * <p>The sampling is fixed: the user's bucket is the first 4 bytes of the SHA-256 of {@code "<flag>:<id>"},
 * modulo 10 thousand, and the split's is that of {@code "<flag>:split:<id>"}. Two things to watch when porting:
 *
 * <ul>
 *   <li>the order of the variants in the split is that of the UTF-8 bytes (Erlang's), not the UTF-16 one of
 *       {@code String.compareTo};
 *   <li>rounding is Elixir's: the half goes away from zero.
 * </ul>
 */
final class Flags {
    private Flags() {}

    private static final byte[] REPLACEMENT = {(byte) 0xEF, (byte) 0xBF, (byte) 0xBD};

    /** The UTF-8 of the text, as JS would do it: a lone half of a pair becomes U+FFFD (and not "?"). */
    static byte[] utf8(String value) {
        CharsetEncoder encoder = StandardCharsets.UTF_8.newEncoder()
                .onMalformedInput(CodingErrorAction.REPLACE)
                .onUnmappableCharacter(CodingErrorAction.REPLACE)
                .replaceWith(REPLACEMENT);
        try {
            ByteBuffer out = encoder.encode(CharBuffer.wrap(value));
            byte[] bytes = new byte[out.remaining()];
            out.get(bytes);
            return bytes;
        } catch (CharacterCodingException e) {
            return value.getBytes(StandardCharsets.UTF_8);
        }
    }

    static boolean isNumber(Object value) {
        return value instanceof Number;
    }

    /** JS's {@code String(n)}, which is the api's {@code text/1} for a number: 30.0 becomes "30". */
    static String jsNumber(double value) {
        if (value == 0) return "0";
        // the shortest digits that go back to the same number, like JS: 1.2345678901234568e20 becomes
        // "123456789012345680000", and not the exact value of the double
        BigDecimal exact = new BigDecimal(Double.toString(value)).stripTrailingZeros();
        String sign = exact.signum() < 0 ? "-" : "";
        exact = exact.abs();
        String digits = exact.unscaledValue().toString();
        int k = digits.length();
        int n = k - exact.scale(); // the position of the point, as in ECMAScript's Number::toString
        String out;
        if (k <= n && n <= 21) {
            StringBuilder sb = new StringBuilder(digits);
            for (int i = k; i < n; i++) sb.append('0');
            out = sb.toString();
        } else if (0 < n && n <= 21) {
            out = digits.substring(0, n) + "." + digits.substring(n);
        } else if (-6 < n && n <= 0) {
            StringBuilder sb = new StringBuilder("0.");
            for (int i = 0; i < -n; i++) sb.append('0');
            out = sb.append(digits).toString();
        } else {
            int e = n - 1;
            out = digits.charAt(0) + (k > 1 ? "." + digits.substring(1) : "") + "e" + (e >= 0 ? "+" : "-") + Math.abs(e);
        }
        return sign + out;
    }

    /** The text of a value, like the api's {@code text/1}: numbers and booleans become text; the rest, empty. */
    static String text(Object value) {
        if (value instanceof String) return (String) value;
        if (value instanceof Boolean) return ((Boolean) value) ? "true" : "false";
        if (value instanceof Long || value instanceof Integer || value instanceof Short || value instanceof Byte) {
            return value.toString();
        }
        if (value instanceof Number) {
            double d = ((Number) value).doubleValue();
            if (Double.isFinite(d)) return jsNumber(d);
        }
        return "";
    }

    /** The bucket, from 0 to 9999, of {@code id} in the flag {@code key}. */
    static int bucket(String key, String id) {
        byte[] digest;
        try {
            digest = MessageDigest.getInstance("SHA-256").digest(utf8(key + ":" + id));
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException(e); // every Java has SHA-256
        }
        long n = ((digest[0] & 0xFFL) << 24) | ((digest[1] & 0xFFL) << 16) | ((digest[2] & 0xFFL) << 8) | (digest[3] & 0xFFL);
        return (int) (n % 10_000);
    }

    /** Elixir's {@code round/1}: the half goes away from zero. */
    static long round(double n) {
        double a = Math.abs(n);
        double f = Math.floor(a);
        double r = a - f >= 0.5 ? f + 1 : f;
        return (long) (n < 0 ? -r : r);
    }

    private static boolean inside(String key, String id, Object percent) {
        // from 100 up, everyone (with an id or without), as Fita decides
        if (isNumber(percent) && ((Number) percent).doubleValue() >= 100) return true;
        if (id.isEmpty()) return false;
        if (!isNumber(percent) || !Double.isFinite(((Number) percent).doubleValue())) return false;
        return bucket(key, id) < round(((Number) percent).doubleValue() * 100);
    }

    private static int compareBytes(byte[] a, byte[] b) {
        int n = Math.min(a.length, b.length);
        for (int i = 0; i < n; i++) {
            int x = a[i] & 0xFF;
            int y = b[i] & 0xFF;
            if (x != y) return x - y;
        }
        return a.length - b.length;
    }

    private static String split(String key, String id, Object shares) {
        int point = id.isEmpty() ? 0 : bucket(key + ":split", id);
        if (!(shares instanceof Map)) return null;
        List<Map.Entry<String, Double>> entries = new ArrayList<>();
        for (Map.Entry<?, ?> e : ((Map<?, ?>) shares).entrySet()) {
            Object pct = e.getValue();
            if (isNumber(pct) && ((Number) pct).doubleValue() > 0) {
                entries.add(new java.util.AbstractMap.SimpleEntry<>(String.valueOf(e.getKey()), ((Number) pct).doubleValue()));
            }
        }
        entries.sort((x, y) -> compareBytes(utf8(x.getKey()), utf8(y.getKey())));
        long upto = 0;
        for (Map.Entry<String, Double> e : entries) {
            upto += round(e.getValue() * 100);
            if (point < upto) return e.getKey();
        }
        return null;
    }

    private static boolean matches(Object whoValue, Map<String, Object> context) {
        if (!(whoValue instanceof Map)) return false;
        Map<?, ?> who = (Map<?, ?>) whoValue;
        Object kind = who.get("kind");
        if ("everyone".equals(kind)) return true;
        if ("people".equals(kind)) {
            if (!who.containsKey("value")) return false;
            List<String> wanted = new ArrayList<>();
            for (String item : text(who.get("value")).split(",", -1)) {
                String t = item.trim();
                if (!t.isEmpty()) wanted.add(t);
            }
            String email = text(context.get("email"));
            return wanted.contains(text(context.get("id"))) || (!email.isEmpty() && wanted.contains(email));
        }
        if ("company".equals(kind)) {
            if (!who.containsKey("value")) return false;
            String company = text(who.get("value"));
            return !company.isEmpty() && text(context.get("company")).equals(company);
        }
        if ("property".equals(kind)) {
            if (!(who.containsKey("prop") && who.containsKey("op") && who.containsKey("value"))) return false;
            Object properties = context.get("properties");
            String actual = properties instanceof Map ? text(((Map<?, ?>) properties).get(text(who.get("prop")))) : "";
            if ("!=".equals(who.get("op"))) return !actual.equals(text(who.get("value")));
            return actual.equals(text(who.get("value")));
        }
        if ("device".equals(kind)) {
            return who.containsKey("value") && text(context.get("device")).equals(text(who.get("value")));
        }
        if ("cohort".equals(kind)) {
            if (!who.containsKey("value")) return false;
            Object cohorts = context.get("cohorts");
            List<?> listed = cohorts instanceof List ? (List<?>) cohorts
                    : cohorts == null ? Collections.emptyList() : Collections.singletonList(cohorts);
            String wanted = text(who.get("value"));
            for (Object c : listed) if (c instanceof String && c.equals(wanted)) return true;
            return false;
        }
        return false;
    }

    private static String decide(Map<String, Object> flag, Map<String, Object> context) {
        String id = text(context.get("id"));
        String key = text(flag.get("key"));
        Object rules = flag.get("rules");
        if (!(rules instanceof List)) return null;
        for (Object ruleValue : (List<?>) rules) {
            if (!(ruleValue instanceof Map)) continue;
            Map<?, ?> rule = (Map<?, ?>) ruleValue;
            Object who = rule.get("who");
            if (matches(who == null ? Collections.emptyMap() : who, context) && inside(key, id, rule.get("percent"))) {
                Object shares = rule.get("split");
                String variant = split(key, id, shares == null ? Collections.emptyMap() : shares);
                if (variant != null) return variant;
            }
        }
        return null;
    }

    /** The variant and the value the user gets: {@code {"variant": ..., "value": ...}}. */
    static Map<String, String> evaluate(Map<String, Object> flag, Map<String, Object> context) {
        Object fallback = flag.get("fallback");
        Object variant;
        if (Boolean.TRUE.equals(flag.get("on"))) {
            variant = decide(flag, context);
            if (variant == null) {
                Object rest = flag.get("rest");
                variant = rest != null ? rest : fallback;
            }
        } else {
            variant = fallback;
        }
        List<Map<?, ?>> variants = new ArrayList<>();
        Object raw = flag.get("variants");
        if (raw instanceof List) for (Object v : (List<?>) raw) if (v instanceof Map) variants.add((Map<?, ?>) v);
        boolean known = false;
        for (Map<?, ?> v : variants) if (equal(v.get("key"), variant)) known = true;
        if (!known) variant = fallback;
        Object value = null;
        for (Map<?, ?> v : variants) {
            if (equal(v.get("key"), variant) && v.get("value") != null) {
                value = v.get("value");
                break;
            }
        }
        Map<String, String> out = new LinkedHashMap<>();
        out.put("variant", variant == null ? null : String.valueOf(variant));
        out.put("value", value == null ? "" : value instanceof String ? (String) value : text(value));
        return out;
    }

    private static boolean equal(Object a, Object b) {
        return a == null ? b == null : a.equals(b);
    }

    /** Do this flag's rules ask for the cohort (which only the api knows)? */
    static boolean citesCohort(Map<String, Object> flag) {
        Object rules = flag.get("rules");
        if (!Boolean.TRUE.equals(flag.get("on")) || !(rules instanceof List)) return false;
        for (Object rule : (List<?>) rules) {
            if (rule instanceof Map) {
                Object who = ((Map<?, ?>) rule).get("who");
                if (who instanceof Map && "cohort".equals(((Map<?, ?>) who).get("kind"))) return true;
            }
        }
        return false;
    }

    /** Does the flag have the shape {@code GET /v1/flags/rules} delivers? */
    static boolean isFlagRules(Object value) {
        if (!(value instanceof Map)) return false;
        Map<?, ?> m = (Map<?, ?>) value;
        return m.get("key") instanceof String
                && m.get("fallback") instanceof String
                && m.get("on") instanceof Boolean
                && m.get("variants") instanceof List
                && m.get("rules") instanceof List;
    }
}
