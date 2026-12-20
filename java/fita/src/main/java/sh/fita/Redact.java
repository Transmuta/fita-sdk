package sh.fita;

import java.lang.reflect.Array;
import java.lang.reflect.Method;
import java.math.BigDecimal;
import java.math.BigInteger;
import java.nio.ByteBuffer;
import java.time.OffsetDateTime;
import java.time.ZonedDateTime;
import java.time.temporal.TemporalAccessor;
import java.util.ArrayList;
import java.util.Calendar;
import java.util.Collections;
import java.util.Date;
import java.util.IdentityHashMap;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Optional;
import java.util.Set;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;
import java.util.function.Predicate;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * What does not leave the app (https://fita.sh/docs/sdk, "What does not leave the app").
 *
 * <p>Every log, error, event and span goes through here before entering the queue. Two layers:
 *
 * <ul>
 *   <li><b>always hidden</b>, with no option to turn it off: passwords, secrets, tokens, API keys, private
 *       keys, credentials, {@code authorization}, cookies and CSRF, by the field name, and, in the middle of
 *       any text, {@code Bearer …}, a JWT, the value of a URL parameter with a secret name
 *       ({@code ?token=…}) and that of the field of an object the app wrote into the text ({@link ObjectText});
 *   <li><b>hidden by default, the app chooses</b>: CPF, CNPJ, card and CVV, by the field name and by the
 *       format in any text (a card that passes Luhn, a CPF or a CNPJ with the right check digits).
 *       {@code allow} lets an exact name through, and {@code patterns(false)} turns off the search by
 *       format.
 * </ul>
 *
 * <p>The field name goes through the same redaction as the text, and the search is linear in its size.
 *
 * <p>The name is compared ignoring case and without {@code -} and {@code _} ({@code accessToken},
 * {@code X-Api-Key}, {@code user_password}). And the size is capped: text up to 32,768 characters, 10
 * levels, 200 fields per object (in a log, not counting those the SDK itself adds) and 100 items per list. The
 * rules are those in {@code contract/redact.json}.
 */
final class Redact {
    private Redact() {}

    static final String REDACTED = "[redacted]";
    static final int MAX_STRING = 32 * 1024;
    static final int MAX_DEPTH = 10;
    static final int MAX_KEYS = 200;
    static final int MAX_ITEMS = 100;

    // The names that never leave: no option removes one of them.
    private static final String[] ALWAYS = {
        "senha", "password", "passwd", "secret", "token", "apikey", "privatekey", "credential",
        "authorization", "cookie", "csrf", "xsrf",
    };

    // The names hidden by default, which the app can release with `allow`. "cartao" is Portuguese for card.
    private static final String[] BY_DEFAULT = {"cartao", "card", "cvv", "cpf", "cnpj"};

    private static final Pattern NOT_NAME = Pattern.compile("[^a-z0-9]");

    // Runs of 11 to 19 digits, with a dot, dash, slash or space between them, that do not touch an ASCII
    // letter or a digit on either side (like \b): a hexadecimal id, the release's SHA or a UUID do not become
    // a document. The cost: a CPF glued to a letter ("CPF52998224725") is not found through the text (a field
    // with a sensitive name is still hidden by its name). "_" does not count as a letter.
    private static final Pattern DIGIT_RUN =
            Pattern.compile("(^|[^0-9A-Za-z])([0-9](?:[ ./-]?[0-9]){10,18})(?![0-9A-Za-z])");
    // A URL parameter: after ?, &, ; or a space, or at the start of the text. The start matters: OpenTelemetry
    // records the query without the ? (url.query = "token=…&id=7"), and a log writes "token=abc".
    //
    // The expression matches only the name and the equals sign, and the secret word is looked up in the name, in
    // hideParams. With the word inside it, a URL with "key" repeated and no equals sign made the search backtrack
    // on each letter: 33 KB, from a single request, stalled an app thread for seconds.
    private static final Pattern PARAM = Pattern.compile("(?:^|[?&;\\s])([A-Za-z0-9_-]*+)=");
    private static final String[] SECRET_WORDS = {
        "token", "key", "senha", "secret", "password", "passwd", "code", "signature", "sig", "auth",
    };
    // "Bearer <token>": 8 token characters or more. What is only letters, and short, is a word ("Bearer
    // authentication failed"), and stays.
    private static final Pattern BEARER =
            Pattern.compile("(?<![A-Za-z0-9])bearer[ \\t]++([A-Za-z0-9._~+/=-]{8,}+)", Pattern.CASE_INSENSITIVE);
    private static final Pattern WORD = Pattern.compile("[A-Za-z]{1,19}\\.?");
    // A bare JWT. What comes before it cannot be from its alphabet: without this, a repeated "eyJ" would restart
    // the search every three letters.
    private static final Pattern JWT =
            Pattern.compile("(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]++\\.eyJ[A-Za-z0-9_-]++\\.[A-Za-z0-9_-]*+");

    static String normalize(String name) {
        return NOT_NAME.matcher(name.toLowerCase(Locale.ROOT)).replaceAll("");
    }

    static boolean always(String normalized) {
        for (String item : ALWAYS) if (normalized.contains(item)) return true;
        return false;
    }

    /**
     * The redaction policy: what counts as a secret name, whether to look for documents in text, and what
     * {@code allow} tried to release and could not.
     */
    static final class Policy {
        final boolean patterns;
        final List<String> refused;
        private final Set<String> allowed;
        private final List<String> added;
        private final List<Pattern> expressions;

        Policy(List<String> fields, List<Pattern> expressions, List<String> allow, boolean patterns) {
            this.patterns = patterns;
            List<String> addedList = new ArrayList<>();
            for (String f : fields == null ? Collections.<String>emptyList() : fields) {
                if (f == null) continue;
                String n = normalize(f);
                if (!n.isEmpty()) addedList.add(n);
            }
            this.added = addedList;
            List<Pattern> exprs = new ArrayList<>();
            for (Pattern p : expressions == null ? Collections.<Pattern>emptyList() : expressions) if (p != null) exprs.add(p);
            this.expressions = exprs;
            Set<String> allowedSet = new LinkedHashSet<>();
            List<String> refusedList = new ArrayList<>();
            for (String name : allow == null ? Collections.<String>emptyList() : allow) {
                if (name == null) continue;
                String n = normalize(name);
                if (n.isEmpty()) continue;
                if (always(n)) refusedList.add(name);
                else allowedSet.add(n);
            }
            this.allowed = allowedSet;
            this.refused = Collections.unmodifiableList(refusedList);
        }

        static Policy defaults() {
            return new Policy(null, null, null, true);
        }

        boolean isSecretName(String name) {
            String n = normalize(name);
            if (always(n)) return true;
            if (allowed.contains(n)) return false;
            for (String item : BY_DEFAULT) if (n.contains(item)) return true;
            for (String item : added) if (n.contains(item)) return true;
            for (Pattern p : expressions) {
                try {
                    if (p.matcher(name).find()) return true;
                } catch (RuntimeException | StackOverflowError e) {
                    // an app expression that fails hides nothing, and does not stop the sending
                }
            }
            return false;
        }
    }

    private static boolean luhn(String digits) {
        int total = 0;
        int n = digits.length();
        for (int i = 0; i < n; i++) {
            int d = digits.charAt(n - 1 - i) - '0';
            if (i % 2 == 1) {
                d *= 2;
                if (d > 9) d -= 9;
            }
            total += d;
        }
        return total % 10 == 0;
    }

    private static boolean allSame(String d) {
        for (int i = 1; i < d.length(); i++) if (d.charAt(i) != d.charAt(0)) return false;
        return true;
    }

    private static boolean cpfOk(String d) {
        if (allSame(d)) return false;
        for (int size = 9; size <= 10; size++) {
            int total = 0;
            for (int i = 0; i < size; i++) total += (d.charAt(i) - '0') * (size + 1 - i);
            int r = (total * 10) % 11;
            if ((r == 10 ? 0 : r) != d.charAt(size) - '0') return false;
        }
        return true;
    }

    private static final int[] CNPJ_12 = {5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2};
    private static final int[] CNPJ_13 = {6, 5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2};

    private static boolean cnpjOk(String d) {
        if (allSame(d)) return false;
        for (int size = 12; size <= 13; size++) {
            int[] weights = size == 12 ? CNPJ_12 : CNPJ_13;
            int total = 0;
            for (int i = 0; i < size; i++) total += (d.charAt(i) - '0') * weights[i];
            int r = total % 11;
            if ((r < 2 ? 0 : 11 - r) != d.charAt(size) - '0') return false;
        }
        return true;
    }

    private static boolean isDocument(String run) {
        StringBuilder digits = new StringBuilder(run.length());
        for (int i = 0; i < run.length(); i++) {
            char c = run.charAt(i);
            if (c >= '0' && c <= '9') digits.append(c);
        }
        String d = digits.toString();
        int n = d.length();
        return (n == 11 && cpfOk(d))
                || (n == 14 && cnpjOk(d))
                // all digits the same (a zeroed UUID) pass Luhn, and are not a card
                || (n >= 13 && n <= 19 && !allSame(d) && luhn(d));
    }

    private static boolean hasDigit(String s) {
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            if (c >= '0' && c <= '9') return true;
        }
        return false;
    }

    /** The text with the {@code group} of each match that {@code secret} accepts replaced by {@code [redacted]}. */
    private static String hide(String text, Pattern pattern, int group, Predicate<String> secret) {
        Matcher m = pattern.matcher(text);
        StringBuilder out = null;
        int from = 0;
        while (m.find()) {
            if (!secret.test(m.group(group))) continue;
            if (out == null) out = new StringBuilder(text.length());
            out.append(text, from, m.start(group)).append(REDACTED);
            from = m.end(group);
        }
        return out == null ? text : out.append(text, from, text.length()).toString();
    }

    private static boolean secretParam(String name) {
        String lower = name.toLowerCase(Locale.ROOT);
        for (String word : SECRET_WORDS) if (lower.contains(word)) return true;
        return false;
    }

    // what ends the value of a parameter
    private static final String PARAM_END = "&# \t\n\u000b\f\r\"'";

    /**
     * Was the value starting at {@code i} already redacted as the field of an object? It is in quotes, or it is a
     * whole {@code [redacted]}. Without this, {@code {id=7, password=x, name=Ana}} would lose the comma.
     */
    private static boolean alreadyHidden(String text, int i) {
        if (ObjectText.quoteAt(text, i) >= 0) return true;
        if (!text.startsWith(REDACTED, i)) return false;
        int after = i + REDACTED.length();
        return after == text.length() || (",}])" + PARAM_END).indexOf(text.charAt(after)) >= 0;
    }

    /** The text with the value of each parameter with a secret name hidden. */
    private static String hideParams(String text) {
        Matcher m = PARAM.matcher(text);
        StringBuilder out = null;
        int from = 0;
        for (int at = 0; at <= text.length() && m.find(at); ) {
            at = m.end();
            if (!secretParam(m.group(1)) || alreadyHidden(text, at)) continue;
            if (out == null) out = new StringBuilder(text.length());
            out.append(text, from, at).append(REDACTED);
            // the separator of the next one is not part of the value
            while (at < text.length() && PARAM_END.indexOf(text.charAt(at)) < 0) at++;
            from = at;
        }
        return out == null ? text : out.append(text, from, text.length()).toString();
    }

    /**
     * The text without credentials (the {@code Bearer}, the JWT, the field of an object written into the text and
     * the parameter with a secret name), always, and without card, CPF and CNPJ when the policy looks for them. The
     * order matters: a document replaced in the middle of a JWT would break it apart, and in
     * {@code authorization:Bearer abc} the field and the parameter only go up to the space.
     */
    static String redactText(String value, Policy policy) {
        String out = value.length() > MAX_STRING ? Text.cut(value, MAX_STRING) + "…" : value;
        out = hide(out, BEARER, 1, token -> !WORD.matcher(token).matches());
        if (out.contains("eyJ")) out = hide(out, JWT, 0, token -> true);
        if (out.indexOf(':') >= 0 || out.indexOf('=') >= 0) out = ObjectText.hide(out, policy);
        if (policy.patterns && hasDigit(out)) out = hide(out, DIGIT_RUN, 2, Redact::isDocument);
        return out.indexOf('=') >= 0 ? hideParams(out) : out;
    }

    /**
     * A copy of the value that can become JSON (maps, lists, texts, numbers, booleans and nulls), already
     * without what cannot leave. It never throws: what cannot be read (a {@code toString} that throws, a
     * cycle, a strange type) becomes text.
     */
    static Object redact(Object value, Policy policy) {
        return redact(value, policy, false);
    }

    // log: the value is the data of a log, and the fields the SDK puts in it do not count towards the cap
    private static Object redact(Object value, Policy policy, boolean log) {
        try {
            return new Walker(policy, log).walk(value, 0);
        } catch (Throwable e) {
            return "[unreadable]";
        }
    }

    /** The redacted copy of a map, always a map (empty if it failed). */
    static Map<String, Object> redactMap(Map<String, ?> value, Policy policy) {
        return redactMap(value, policy, false);
    }

    @SuppressWarnings("unchecked")
    private static Map<String, Object> redactMap(Map<String, ?> value, Policy policy, boolean log) {
        Object out = redact(value, policy, log);
        return out instanceof Map ? (Map<String, Object>) out : new LinkedHashMap<>();
    }

    // The ids the SDK itself adds pass untouched when they have the shape of an id: 32 lowercase hexadecimal
    // characters in the log's trace_id and in the error's event_id and contexts.trace.trace_id, 16 in span_id.
    // With another shape, in another field or in another type of item, redaction applies as always.
    private static final Pattern TRACE_ID = Pattern.compile("[0-9a-f]{32}");
    private static final Pattern SPAN_ID = Pattern.compile("[0-9a-f]{16}");
    private static final Map<String, Object[][]> IDS = new LinkedHashMap<>();

    static {
        IDS.put("log", new Object[][] {{new String[] {"trace_id"}, TRACE_ID}, {new String[] {"span_id"}, SPAN_ID}});
        IDS.put("error", new Object[][] {
            {new String[] {"event_id"}, TRACE_ID},
            {new String[] {"contexts", "trace", "trace_id"}, TRACE_ID},
            {new String[] {"contexts", "trace", "span_id"}, SPAN_ID},
        });
    }

    // The fields the SDK itself adds to a log, besides flag.<name>. They are left out of the field cap, which is for
    // the app's fields: counted together, a log with 200 fields lost its own message.
    private static final Set<String> LOG_FIELDS =
            Set.of("dt", "level", "message", "service", "env", "release", "user_id", "trace_id", "span_id", "logger");

    private static Object dig(Object value, String[] path, int upto) {
        Object node = value;
        for (int i = 0; i < upto; i++) {
            if (!(node instanceof Map)) return null;
            node = ((Map<?, ?>) node).get(path[i]);
        }
        return node;
    }

    /** The data of an item ({@code type}: "log", "error", "event"…) redacted, with the SDK's ids untouched. */
    @SuppressWarnings("unchecked")
    static Map<String, Object> redactItem(Object type, Map<String, ?> data, Policy policy) {
        Map<String, Object> clean = redactMap(data, policy, "log".equals(type));
        Object[][] ids = type instanceof String ? IDS.get(type) : null;
        if (ids == null) return clean;
        for (Object[] entry : ids) {
            String[] path = (String[]) entry[0];
            Object value = dig(data, path, path.length);
            if (!(value instanceof String) || !((Pattern) entry[1]).matcher((String) value).matches()) continue;
            Object parent = dig(clean, path, path.length - 1);
            String last = path[path.length - 1];
            if (parent instanceof Map && ((Map<String, Object>) parent).containsKey(last)) {
                ((Map<String, Object>) parent).put(last, value);
            }
        }
        return clean;
    }

    private static final Method IS_RECORD = method(Class.class, "isRecord");
    private static final Method RECORD_COMPONENTS = method(Class.class, "getRecordComponents");

    private static Method method(Class<?> owner, String name) {
        try {
            return owner.getMethod(name);
        } catch (NoSuchMethodException | SecurityException e) {
            return null;
        }
    }

    private static final class Walker {
        private final Policy policy;
        private final Set<Object> seen = Collections.newSetFromMap(new IdentityHashMap<>());

        private final boolean log;

        Walker(Policy policy, boolean log) {
            this.policy = policy;
            this.log = log;
        }

        Object walk(Object v, int depth) {
            if (v == null || v instanceof Boolean) return v;
            if (v instanceof Integer || v instanceof Long || v instanceof Short || v instanceof Byte
                    || v instanceof BigInteger || v instanceof BigDecimal) {
                return v;
            }
            if (v instanceof AtomicInteger || v instanceof AtomicLong) return ((Number) v).longValue();
            if (v instanceof Double || v instanceof Float) {
                double d = ((Number) v).doubleValue();
                return Double.isFinite(d) ? (Object) d : String.valueOf(d);
            }
            if (v instanceof CharSequence || v instanceof Character) return redactText(Text.of(v), policy);
            if (v instanceof Enum) return ((Enum<?>) v).name();
            if (depth >= MAX_DEPTH) return "[…]";
            if (!seen.add(v)) return "[circular]";
            try {
                return container(v, depth);
            } catch (Throwable e) {
                return "[unreadable]";
            } finally {
                seen.remove(v);
            }
        }

        private Object container(Object v, int depth) throws Exception {
            if (v instanceof byte[]) return "[" + ((byte[]) v).length + " bytes]";
            if (v instanceof ByteBuffer) return "[" + ((ByteBuffer) v).remaining() + " bytes]";
            if (v instanceof Date) return ((Date) v).toInstant().toString();
            if (v instanceof Calendar) return ((Calendar) v).toInstant().toString();
            if (v instanceof OffsetDateTime) return ((OffsetDateTime) v).toInstant().toString();
            if (v instanceof ZonedDateTime) return ((ZonedDateTime) v).toInstant().toString();
            if (v instanceof TemporalAccessor) return v.toString();
            if (v instanceof Optional) {
                Optional<?> o = (Optional<?>) v;
                return o.isPresent() ? walk(o.get(), depth) : null;
            }
            if (v instanceof Throwable) return walk(Errors.field((Throwable) v), depth);
            if (v instanceof Map) {
                Map<String, Object> out = new LinkedHashMap<>();
                int count = 0;
                for (Map.Entry<?, ?> e : ((Map<?, ?>) v).entrySet()) {
                    String key = e.getKey() instanceof String ? (String) e.getKey() : Text.of(e.getKey());
                    boolean ours = log && depth == 0 && (LOG_FIELDS.contains(key) || key.startsWith("flag."));
                    if (!ours && ++count > MAX_KEYS) {
                        if (log && depth == 0) continue; // the SDK's come at the end
                        break;
                    }
                    // the name is app text just as much as the value
                    out.put(redactText(key, policy), policy.isSecretName(key) ? REDACTED : walk(e.getValue(), depth + 1));
                }
                return out;
            }
            if (v instanceof Iterable && !isJsonTree(v)) {
                List<Object> out = new ArrayList<>();
                Iterator<?> it = ((Iterable<?>) v).iterator();
                while (it.hasNext() && out.size() < MAX_ITEMS) out.add(walk(it.next(), depth + 1));
                return out;
            }
            if (v.getClass().isArray()) {
                List<Object> out = new ArrayList<>();
                int n = Math.min(Array.getLength(v), MAX_ITEMS);
                for (int i = 0; i < n; i++) out.add(walk(Array.get(v, i), depth + 1));
                return out;
            }
            if (IS_RECORD != null && Boolean.TRUE.equals(IS_RECORD.invoke(v.getClass()))) {
                return record(v, depth);
            }
            return redactText(Text.of(v), policy);
        }

        // Jackson's JsonNode is walked only by its values, without the names, and nothing would hide the password: its
        // text is sent, which is the JSON. By class name (2 and 3 have different packages), without depending on it.
        private static boolean isJsonTree(Object v) {
            for (Class<?> k = v.getClass(); k != null; k = k.getSuperclass()) {
                if (k.getName().endsWith(".jackson.databind.JsonNode")) return true;
            }
            return false;
        }

        // a Java 16+ record becomes an object with its components (the SDK compiles for Java 11)
        private Object record(Object v, int depth) throws Exception {
            Object[] components = (Object[]) RECORD_COMPONENTS.invoke(v.getClass());
            Map<String, Object> out = new LinkedHashMap<>();
            for (Object c : components) {
                if (out.size() >= MAX_KEYS) break;
                String name = (String) c.getClass().getMethod("getName").invoke(c);
                if (policy.isSecretName(name)) {
                    out.put(name, REDACTED);
                    continue;
                }
                Method accessor = (Method) c.getClass().getMethod("getAccessor").invoke(c);
                Object value;
                try {
                    accessor.setAccessible(true);
                    value = accessor.invoke(v);
                } catch (Exception | LinkageError e) {
                    value = "[unreadable]";
                }
                out.put(name, walk(value, depth + 1));
            }
            return out;
        }
    }
}
