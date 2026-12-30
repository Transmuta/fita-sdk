package sh.fita.android;

import java.lang.reflect.Array;
import java.math.BigDecimal;
import java.math.BigInteger;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Calendar;
import java.util.Collection;
import java.util.Collections;
import java.util.Date;
import java.util.HashSet;
import java.util.IdentityHashMap;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * What never leaves the app (https://fita.sh/docs/sdk, "What never leaves the app").
 *
 * <p>Every log, error, event and span goes through here before entering the queue. Two layers:
 *
 * <ul>
 *   <li><b>credentials</b>: passwords, secrets, tokens, API keys, private keys, {@code authorization}, cookies and
 *       CSRF, anywhere in the field name; and, in the middle of any text, {@code Bearer …}, a JWT, the value of a URL
 *       parameter with a secret name ({@code ?token=…}) and that of the field of an object the app wrote into the
 *       text ({@link ObjectText}). {@code Bearer …} and a JWT have no option that releases them;
 *   <li><b>personal data</b>: CPF, CNPJ, card and CVV, as a whole word of the field name and by the format in any
 *       text (a card that passes Luhn, a CPF or a CNPJ with the right check digits). {@code patterns(false)} turns off
 *       the search by format.
 * </ul>
 *
 * <p>What cannot be a secret stays: {@code true}, {@code false} and a count of tokens ({@code prompt_tokens: 812}).
 * And {@code allow} lets any exact name through, credentials included, with a warning. The password of a connection
 * address and what a database wrote of the row have no option that releases them, either ({@link DriverText}).
 *
 * <p>The field name goes through the same redaction as the text, and the search is linear in its size.
 *
 * <p>The name is compared ignoring case and without {@code -} and {@code _} ({@code accessToken},
 * {@code X-Api-Key}, {@code user_password}). And the size is capped: text up to 32,768 characters, 10
 * levels, 200 fields per object (in a log, not counting those the SDK itself adds), 100 items per list and 50
 * thousand objects in all. The rules are those in {@code contract/redact.json}, version 2.
 */
final class Redact {
    private Redact() {}

    static final String REDACTED = "[redacted]";
    static final int MAX_STRING = 32 * 1024;
    static final int MAX_DEPTH = 10;
    static final int MAX_KEYS = 200;
    static final int MAX_ITEMS = 100;

    // Only for a graph where everything points to everything (the entities of an ORM): within the other limits, a dozen
    // such objects would already take hundreds of millions of steps, with the app stopped.
    static final int MAX_OBJECTS = 50_000;

    // The names of credentials, which count anywhere in the field name (accesstoken).
    private static final String[] CREDENTIALS = {
        "senha", "password", "passwd", "secret", "token", "apikey", "privatekey", "credential",
        "authorization", "cookie", "csrf", "xsrf",
    };

    // The names of personal data, which count as a whole word of the field name: card_number and cardNumber, and not
    // discard. "cartao" is Portuguese for card. The last three are the ones people write together.
    private static final Set<String> PERSONAL = new HashSet<>(Arrays.asList(
            "cartao", "cartoes", "card", "cards", "cvv", "cvvs", "cpf", "cpfs", "cnpj", "cnpjs",
            "creditcard", "creditcards", "debitcard", "debitcards", "cardnumber", "cardnumbers"));

    // Runs of 11 to 19 digits, with a dot, dash, slash or space between them, that do not touch an ASCII letter
    // or a digit on either side (like \b): a hexadecimal id, the release's SHA or a UUID do not become a
    // document. The cost: a CPF glued to a letter ("CPF52998224725") is not found through the text (a field
    // with a sensitive name is still hidden by its name). "_" does not count as a letter.
    private static final Pattern DIGIT_RUN =
            Pattern.compile("(^|[^0-9A-Za-z])([0-9](?:[ ./-]?[0-9]){10,18})(?![0-9A-Za-z])");
    private static final String[] SECRET_WORDS = {
        "token", "key", "senha", "secret", "password", "passwd", "code", "signature", "sig", "auth",
    };
    // a colour of the terminal, also written out: it ends in a letter, which is not of the word after it
    private static final String COLOUR = "(?:\u001b|\\\\(?:[uU]001[bB]|[xX]1[bB]|[eE]|033))\\[[0-9;]{0,20}[mM]";
    // "Bearer <token>": 8 token characters or more. What is only letters, and short, is a word ("Bearer
    // authentication failed"), and stays.
    private static final Pattern BEARER = Pattern.compile("(?:^|[^A-Za-z0-9]|" + COLOUR + ")[Bb][Ee][Aa][Rr][Ee][Rr](?:" + COLOUR + ")?"
            + Space.CLASS + "++(?:" + COLOUR + ")?([A-Za-z0-9._~+/=-]{8,}+)");
    private static final Pattern WORD = Pattern.compile("[A-Za-z]{1,19}\\.?");
    // A bare JWT. What comes before it cannot be from its alphabet: without this, a repeated "eyJ" would
    // restart the search every three letters.
    private static final Pattern JWT = Pattern.compile(
            "(?:^|[^A-Za-z0-9_-]|" + COLOUR + ")(eyJ[A-Za-z0-9_-]++\\.eyJ[A-Za-z0-9_-]++\\.[A-Za-z0-9_-]*+)");

    // of the names in the lists above: cvv, cpf
    private static final int SHORTEST = 3;

    /** The name in lower case, with only its letters and digits. No pattern: each field name in a text comes here. */
    static String normalize(String name) {
        String all = name.toLowerCase(Locale.ROOT);
        StringBuilder out = new StringBuilder(all.length());
        for (int i = 0; i < all.length(); i++) {
            char c = all.charAt(i);
            if (lower(c) || (c >= '0' && c <= '9')) out.append(c);
        }
        return out.length() == all.length() ? all : out.toString();
    }

    static boolean isCredential(String normalized) {
        for (String item : CREDENTIALS) if (normalized.contains(item)) return true;
        return false;
    }

    private static boolean upper(char c) {
        return c >= 'A' && c <= 'Z';
    }

    private static boolean lower(char c) {
        return c >= 'a' && c <= 'z';
    }

    /** The words of a name: {@code cardNumber}, {@code CPFCliente} and {@code user.card_2} have card, cpf and card. */
    static List<String> words(String name) {
        List<String> out = new ArrayList<>();
        int start = 0;
        for (int i = 0; i <= name.length(); i++) {
            char c = i < name.length() ? name.charAt(i) : ' ';
            boolean letter = upper(c) || lower(c);
            // a capital opens a word after a small letter and, in a run of capitals, before one
            boolean opens = upper(c) && i > start
                    && (lower(name.charAt(i - 1)) || (i + 1 < name.length() && lower(name.charAt(i + 1))));
            if (letter && !opens) continue;
            if (i > start) out.add(name.substring(start, i).toLowerCase(Locale.ROOT));
            start = letter ? i : i + 1;
        }
        return out;
    }

    /**
     * Can the value not be a secret? {@code hasPassword: true}, and a count: a number under {@code tokens}, in the
     * plural, with nothing else of a credential in the name. Any other number may be one ({@code reset_token:
     * 482913}).
     */
    private static boolean harmless(String name, Object value, Check secret) {
        if (value instanceof Boolean) return true;
        if (!(value instanceof Number)) return false;
        StringBuilder rest = new StringBuilder();
        boolean count = false;
        for (String word : words(name)) {
            if (word.equals("tokens")) count = true;
            else rest.append(word);
        }
        return count && !secret.hide(rest.toString());
    }

    private static final Pattern BARE_NUMBER = Pattern.compile("-?[0-9]{1,30}(?:\\.[0-9]{1,30})?");

    /**
     * The value written bare in a text: the boolean or the number, without the comma, semicolon or closing bracket at
     * its end; any other is the text itself.
     */
    static Object bareValue(String text) {
        int end = text.length();
        while (end > 0 && ",;)}]".indexOf(text.charAt(end - 1)) >= 0) end--;
        String value = text.substring(0, end);
        if (value.equalsIgnoreCase("true")) return true;
        if (value.equalsIgnoreCase("false")) return false;
        return BARE_NUMBER.matcher(value).matches() ? (Object) 0 : text;
    }

    /**
     * The redaction policy: what counts as a secret name, whether to look for documents in text, and which
     * credentials {@code allow} released.
     */
    static final class Policy {
        final boolean patterns;
        /** The names in {@code allow} that are a credential's: the app chose to send them, and the SDK warns. */
        final List<String> released;
        private final Set<String> allowed = new LinkedHashSet<>();
        private final List<String> added = new ArrayList<>();
        private final List<Pattern> expressions = new ArrayList<>();

        Policy(List<String> fields, List<Pattern> expressions, List<String> allow, boolean patterns) {
            this.patterns = patterns;
            for (String f : fields == null ? Collections.<String>emptyList() : fields) {
                String n = f == null ? "" : normalize(f);
                if (!n.isEmpty()) added.add(n);
            }
            for (Pattern p : expressions == null ? Collections.<Pattern>emptyList() : expressions) {
                if (p != null) this.expressions.add(p);
            }
            List<String> credentials = new ArrayList<>();
            for (String name : allow == null ? Collections.<String>emptyList() : allow) {
                String n = name == null ? "" : normalize(name);
                if (n.isEmpty()) continue;
                allowed.add(n);
                if (isCredential(n)) credentials.add(name);
            }
            released = Collections.unmodifiableList(credentials);
        }

        static Policy defaults() {
            return new Policy(null, null, null, true);
        }

        // what the app chose comes first: the name it lets through, and the one it hides whatever the value
        private Boolean chosen(String name, String normalized) {
            if (allowed.contains(normalized)) return false;
            for (String item : added) if (normalized.contains(item)) return true;
            for (Pattern p : expressions) {
                try {
                    if (p.matcher(name).find()) return true;
                } catch (RuntimeException | StackOverflowError e) {
                    // an app expression that fails hides nothing, and does not stop the sending
                }
            }
            return null;
        }

        /** Does the name alone, or with a text, hide the value? */
        boolean isSecretName(String name) {
            return isSecret(name, null);
        }

        /** Is {@code value} hidden by the field name? */
        boolean isSecret(String name, Object value) {
            String n = normalize(name);
            Boolean app = chosen(name, n);
            if (app != null) return app;
            // id, x, ok: a dump is full of them, and none of the lists has a name this short
            return n.length() >= SHORTEST && (isCredential(n) || isPersonal(name)) && !harmless(name, value, Redact::isCredential);
        }

        private static final Pattern TIME = Pattern.compile("[0-9]+(?:\\.[0-9]+)?(?:ms|[u\u00b5\u03bcn]?s)");

        private static boolean isPersonal(String name) {
            for (String word : words(name)) if (PERSONAL.contains(word)) return true;
            return false;
        }

        /** The same for a parameter in a text ({@code ?code=…}), whose list of names is longer. */
        boolean isSecretParam(String name, String value) {
            if (!secretParam(name)) return false;
            String n = normalize(name);
            Boolean app = chosen(name, n);
            if (app != null) return app;
            return !(n.equals("decode") && isTime(value)) && !harmless(name, bareValue(value), Redact::secretParam);
        }

        /** Ecto's time to read the rows, {@code decode=1.5ms}: the name has "code" in it. */
        private static boolean isTime(String value) {
            return TIME.matcher(value).matches();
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

    /** Is this text something to hide? Java's {@code Predicate} only exists on Android from API 24 on. */
    private interface Check {
        boolean hide(String text);
    }

    private static String hide(String text, Pattern pattern, int group, Check check) {
        Matcher m = pattern.matcher(text);
        StringBuilder sb = null;
        int last = 0;
        while (m.find()) {
            if (check != null && !check.hide(m.group(group))) continue;
            if (sb == null) sb = new StringBuilder(text.length());
            sb.append(text, last, m.start(group)).append(REDACTED);
            last = m.end(group);
        }
        return sb == null ? text : sb.append(text, last, text.length()).toString();
    }

    private static boolean secretParam(String name) {
        String lower = name.toLowerCase(Locale.ROOT);
        for (String word : SECRET_WORDS) if (lower.contains(word)) return true;
        return false;
    }

    /**
     * Was the value starting at {@code i} already redacted as the field of an object? It is in quotes, or it is
     * a whole {@code [redacted]}. Without this, {@code {id=7, password=x, name=Ana}} would lose the comma.
     */
    private static boolean alreadyHidden(String text, int i) {
        if (ObjectText.quoteAt(text, i) >= 0) return true;
        if (!text.startsWith(REDACTED, i)) return false;
        int after = i + REDACTED.length();
        return after == text.length() || ",}])".indexOf(text.charAt(after)) >= 0 || endsValue(text.charAt(after));
    }

    /**
     * The text with the value of each parameter with a secret name hidden. A parameter comes after ?, &, ; or a space,
     * or at the start of the text. The start matters: OpenTelemetry records the query without the ? (url.query =
     * "token=…&id=7"), and a log writes "token=abc".
     *
     * <p>From each equals sign back to where its name starts, and with no expression: what {@code \s} is depends on
     * the device, and a space it does not know would let the secret through.
     */
    static String hideParams(String text, Policy policy, WholeSecrets.Cover cover) {
        DriverText.Copy out = new DriverText.Copy(text);
        for (int from = 0, equals = text.indexOf('='); equals >= 0; equals = text.indexOf('=', from)) {
            int start = equals;
            while (start > from && ObjectText.isName(text.charAt(start - 1))) start--;
            boolean opens = start == 0 || (start > from && opensParam(text.charAt(start - 1)));
            from = equals + 1;
            if (!opens || start == equals || alreadyHidden(text, from)) continue;
            String name = text.substring(start, equals);
            if (!secretParam(name)) continue;
            // the separator of the next one is not part of the value
            int end = from;
            while (end < text.length() && !endsValue(text.charAt(end))) end++;
            if (!policy.isSecretParam(name, text.substring(from, end))) continue;
            out.put(from, end, cover.of(text.substring(from, end)));
            from = end;
        }
        return out.end();
    }

    private static boolean opensParam(char c) {
        return c == '?' || c == '&' || c == ';' || c == '\n' || c == '\r' || Space.is(c);
    }

    // an unusual space is part of the value: nobody knows which side of it the secret is on
    private static boolean endsValue(char c) {
        return "&# \t\n\r\"'".indexOf(c) >= 0;
    }

    private static boolean hasBearer(String s) {
        // from each b, which the system finds faster than a comparison at each character of a long text
        for (char b : new char[] {'b', 'B'}) {
            for (int i = s.indexOf(b); i >= 0; i = s.indexOf(b, i + 1)) if (s.regionMatches(true, i, "bearer", 0, 6)) return true;
        }
        return false;
    }

    /**
     * The text without credentials (the {@code Bearer}, the JWT, the field of an object written into the text
     * and the parameter with a secret name), always, and without card, CPF and CNPJ when the policy looks for
     * them. The order matters: a document replaced in the middle of a JWT would break it apart, and in
     * {@code authorization:Bearer abc} the field and the parameter only go up to the space.
     */
    static String redactText(String value, Policy policy) {
        return redactText(value, policy, Known.NOTHING);
    }

    private static String redactText(String value, Policy policy, Known known) {
        String out = value;
        if (out.length() > MAX_STRING && out.codePointCount(0, out.length()) > MAX_STRING) {
            out = out.substring(0, out.offsetByCodePoints(0, MAX_STRING)) + "…";
        }
        out = WholeSecrets.around(out, policy, text -> DriverText.clean(text, known));
        // the tokens again: the colours that left with the query may have been in the middle of one
        return hideSecrets(hideTokens(out), policy);
    }

    /** {@code Bearer …} and the JWT, which no option lets through. */
    static String hideTokens(String text) {
        String out = hasBearer(text) ? hide(text, BEARER, 1, token -> !WORD.matcher(token).matches()) : text;
        return out.contains("eyJ") ? hide(out, JWT, 1, null) : out;
    }

    /** The secrets of a text, by the name of the field or of the parameter, and the documents. */
    static String hideSecrets(String text, Policy policy) {
        String out = hasFields(text) ? ObjectText.hide(text, policy, null) : text;
        if (policy.patterns && hasDigit(out)) out = hide(out, DIGIT_RUN, 2, Redact::isDocument);
        return hasFields(out) ? WholeSecrets.hideLong(hideParams(out, policy, value -> REDACTED), policy) : out;
    }

    private static boolean hasFields(String text) {
        return text.indexOf(':') >= 0 || text.indexOf('=') >= 0;
    }

    /**
     * A copy of the value that can become JSON (maps, lists, texts, numbers, booleans and nulls), already
     * without what cannot leave. It never throws: what cannot be read (a {@code toString} that throws, a cycle,
     * a strange type) becomes text.
     */
    static Object redact(Object value, Policy policy) {
        return redact(value, policy, false, Known.NOTHING);
    }

    // log: the value is the data of a log, and the fields the SDK puts in it do not count towards the cap
    private static Object redact(Object value, Policy policy, boolean log, Known known) {
        try {
            return new Walker(policy, log).walk(value, 0, known);
        } catch (Throwable e) {
            return "[unreadable]";
        }
    }

    /** The redacted copy of a map, always a map (empty if it failed). */
    @SuppressWarnings("unchecked")
    private static Map<String, Object> redactMap(Map<String, ?> value, Policy policy, boolean log, Known known) {
        Object out = redact(value, policy, log, known);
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

    // The fields the SDK itself adds to a log, besides flag.<name>. They are left out of the field cap, which
    // is for the app's fields: counted together, a log with 200 fields lost its own message.
    private static final Set<String> LOG_FIELDS = new HashSet<>(Arrays.asList(
            "dt", "level", "message", "service", "env", "release", "user_id", "trace_id", "span_id", "logger", "screen"));

    private static Object dig(Object value, String[] path, int upto) {
        Object node = value;
        for (int i = 0; i < upto; i++) {
            if (!(node instanceof Map)) return null;
            node = ((Map<?, ?>) node).get(path[i]);
        }
        return node;
    }

    /**
     * Goes through one log, for nothing: the first one loads the classes and compiles their patterns, and that would be
     * on the thread of whoever writes it.
     */
    static void warmUp(Policy policy) {
        Map<String, Object> log = new LinkedHashMap<>();
        log.put("message", "select a from b where c = 'd'");
        log.put("params", Collections.singletonList("e"));
        redactItem("log", log, policy);
    }

    /** The data of an item ({@code type}: "log", "error", "event"…) redacted, with the SDK's ids untouched. */
    @SuppressWarnings("unchecked")
    static Map<String, Object> redactItem(Object type, Map<String, ?> data, Policy policy) {
        Map<String, Object> clean = redactMap(data, policy, "log".equals(type), Known.of(type, data));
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

    private static final class Walker {
        private final Policy policy;
        private final Set<Object> seen = Collections.newSetFromMap(new IdentityHashMap<>());

        private final boolean log;
        private int objects;

        Walker(Policy policy, boolean log) {
            this.policy = policy;
            this.log = log;
        }

        Object walk(Object v, int depth, Known known) {
            if (v == null || v instanceof Boolean) return v;
            if (v instanceof Integer || v instanceof Long || v instanceof Short || v instanceof Byte
                    || v instanceof BigInteger || v instanceof BigDecimal) {
                return v;
            }
            if (v instanceof AtomicInteger || v instanceof AtomicLong) return ((Number) v).longValue();
            if (v instanceof Double || v instanceof Float) {
                double d = ((Number) v).doubleValue();
                return Json.finite(d) ? (Object) d : String.valueOf(d);
            }
            if (v instanceof CharSequence || v instanceof Character) return redactText(Text.of(v), policy, known);
            if (v instanceof Enum) return ((Enum<?>) v).name();
            if (depth >= MAX_DEPTH || ++objects > MAX_OBJECTS) return "[…]";
            if (!seen.add(v)) return "[circular]";
            try {
                return container(v, depth, known);
            } catch (Throwable e) {
                return "[unreadable]";
            } finally {
                seen.remove(v);
            }
        }

        private Object container(Object v, int depth, Known known) {
            if (v instanceof byte[]) return "[" + ((byte[]) v).length + " bytes]";
            if (v instanceof ByteBuffer) return "[" + ((ByteBuffer) v).remaining() + " bytes]";
            // the java.time dates (API 26) fall through to toString, which is already ISO 8601
            if (v instanceof Date) return Clock.iso(((Date) v).getTime());
            if (v instanceof Calendar) return Clock.iso(((Calendar) v).getTimeInMillis());
            if (v instanceof Throwable) return walk(Errors.field((Throwable) v), depth, known);
            if (v instanceof Map) return fields(fieldsOf((Map<?, ?>) v, depth), depth, known);
            if (v instanceof Iterable && !isJsonTree(v)) {
                List<Object> out = new ArrayList<>();
                Iterator<?> it = ((Iterable<?>) v).iterator();
                while (it.hasNext() && out.size() < MAX_ITEMS) out.add(walk(it.next(), depth + 1, known));
                return out;
            }
            if (v.getClass().isArray()) {
                List<Object> out = new ArrayList<>();
                int n = Math.min(Array.getLength(v), MAX_ITEMS);
                for (int i = 0; i < n; i++) out.add(walk(Array.get(v, i), depth + 1, known));
                return out;
            }
            return redactText(Text.of(v), policy, known);
        }

        // the ones that go, up to the cap, as they are
        private Map<String, Object> fieldsOf(Map<?, ?> map, int depth) {
            Map<String, Object> out = new LinkedHashMap<>();
            int count = 0;
            for (Map.Entry<?, ?> e : map.entrySet()) {
                String key = e.getKey() instanceof String ? (String) e.getKey() : Text.of(e.getKey());
                boolean ours = log && depth == 0 && (LOG_FIELDS.contains(key) || key.startsWith("flag."));
                if (!ours && ++count > MAX_KEYS) {
                    if (log && depth == 0) continue; // the SDK's come at the end
                    break;
                }
                out.put(key, e.getValue());
            }
            return out;
        }

        private Map<String, Object> fields(Map<String, Object> fields, int depth, Known known) {
            Map<String, Object> out = new LinkedHashMap<>();
            Known inside = !known.mysql && Mysql.isError(fields) ? known.withMysql() : known;
            boolean query = known.query || QueryFields.hasQuery(fields);
            boolean listed = depth == 0 && QueryFields.waitsForParameters(fields);
            boolean gorm = QueryFields.isGorm(fields);
            for (Map.Entry<String, Object> e : fields.entrySet()) {
                String key = e.getKey();
                Object value = e.getValue();
                boolean parameters = ((query || listed) && QueryFields.isBind(key)) || (listed && QueryFields.isListed(key, value));
                boolean hidden = (parameters && !isEmpty(value)) || ObjectText.isConsidered(key)
                        || policy.isSecret(key, value);
                if (query && key.equals("where") && value instanceof String) {
                    // a database's sentence in it is read before the piece takes the number that tells which database it is
                    Known plain = inside.withoutQuery();
                    value = WholeSecrets.around((String) value, policy, text -> StatementValues.hideIn(DriverText.clean(text, plain), false));
                }
                // only the query's own fields are read as one, and in an ORM's logger the message too
                Known its = query && QueryFields.isQuery(key) ? inside.withQuery(gorm) : inside;
                // the name is app text just as much as the value; what decides whether to hide the value is the name
                // from before
                Object clean = hidden ? REDACTED : walk(value, depth + 1, its);
                out.put(redactText(key, policy), clean);
            }
            return out;
        }

        // says nothing of a parameter
        private boolean isEmpty(Object value) {
            if (value instanceof Collection) return ((Collection<?>) value).isEmpty();
            return value == null || value instanceof Boolean || (value.getClass().isArray() && Array.getLength(value) == 0);
        }

        // Jackson's JsonNode is walked only by its values, without the names, and nothing would hide the
        // password: its text is sent, which is the JSON. By class name (2 and 3 have different packages),
        // without depending on it.
        private static boolean isJsonTree(Object v) {
            for (Class<?> k = v.getClass(); k != null; k = k.getSuperclass()) {
                if (k.getName().endsWith(".jackson.databind.JsonNode")) return true;
            }
            return false;
        }
    }
}
