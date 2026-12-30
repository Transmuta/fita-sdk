package sh.fita;

import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.ArrayList;
import java.util.Collections;
import java.util.IdentityHashMap;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;

/**
 * The error in Sentry's format, which Fita's ingest reads ({@code POST /api/<n>/envelope/}).
 *
 * <p>Using their protocol, and not one of our own, is what lets the same server accept both the Sentry SDKs
 * and Fita's without two entry points.
 *
 * <p>The stack goes from the oldest frame to the newest, and the last one is where it broke (the opposite of
 * Java's order). The chain of causes ({@code getCause()}) goes from the deepest cause to the error the app saw,
 * which comes last. The errors gathered in one ({@link #inner}) come right before it. A Java stack only has class, method, file and line: no variables and no source code.
 */
final class Errors {
    private Errors() {}

    static final int MAX_FRAMES = 50;
    static final int MAX_CAUSES = 5;
    // the chain and the errors inside each one, together
    static final int MAX_VALUES = 10;
    static final String NOTHING = "No error was given";

    // the packages that are not the app's: the JVM, Kotlin and the SDK itself
    private static final String[] LIBRARY = {
        "java.", "javax.", "jdk.", "sun.", "com.sun.", "kotlin.", "kotlinx.", "sh.fita.",
    };

    static boolean inApp(String className) {
        if (className == null) return false;
        for (String prefix : LIBRARY) if (className.startsWith(prefix)) return false;
        return true;
    }

    /** The type name without the package, as Sentry shows it ({@code IllegalStateException}). */
    static String typeName(Throwable t) {
        String name = t.getClass().getName();
        int dot = name.lastIndexOf('.');
        return dot >= 0 ? name.substring(dot + 1) : name;
    }

    private static String packageName(Throwable t) {
        String name = t.getClass().getName();
        int dot = name.lastIndexOf('.');
        return dot >= 0 ? name.substring(0, dot) : "";
    }

    /** The policy of the SDK that is on, by which a message is read: what it says before {@code Fita.init} is the default. */
    static volatile Redact.Policy policy = Redact.Policy.defaults();

    /** The message, without the values of the row a database driver writes in it, or in that of the errors around its. */
    static String message(Throwable t) {
        String m = rawMessage(t);
        if (m.isEmpty()) return m;
        for (Throwable link : chain(t, MAX_CAUSES)) {
            for (String values : ErrorDetails.rowValues(link)) m = m.replace(values, Redact.REDACTED);
        }
        return Secrets.around(m, policy, it -> DriverText.clean(it, false, DriverText.Known.NOTHING));
    }

    private static String rawMessage(Throwable t) {
        try {
            String m = t.getMessage();
            return m == null ? "" : m;
        } catch (Throwable e) {
            return "";
        }
    }

    // up to three of the messages inside an error that has none of its own
    private static String innerMessages(Throwable t) {
        Set<String> out = new LinkedHashSet<>();
        for (Throwable inner : inner(t)) {
            String m = message(inner);
            if (!m.isEmpty() && out.size() < 3) out.add(m);
        }
        return String.join("; ", out);
    }

    private static StackTraceElement[] trace(Throwable t) {
        try {
            StackTraceElement[] st = t.getStackTrace();
            return st == null ? new StackTraceElement[0] : st;
        } catch (Throwable e) {
            return new StackTraceElement[0];
        }
    }

    /** The stack frames, from oldest to newest, with at most the 50 closest to the error. */
    static List<Map<String, Object>> frames(Throwable t) {
        StackTraceElement[] st = trace(t);
        int n = Math.min(st.length, MAX_FRAMES);
        List<Map<String, Object>> out = new ArrayList<>(n);
        for (int i = n - 1; i >= 0; i--) {
            StackTraceElement e = st[i];
            if (e == null) continue;
            Map<String, Object> frame = new LinkedHashMap<>();
            frame.put("filename", e.getFileName() == null ? "" : e.getFileName());
            frame.put("function", e.getMethodName());
            frame.put("module", e.getClassName());
            if (e.getLineNumber() > 0) frame.put("lineno", e.getLineNumber());
            frame.put("in_app", inApp(e.getClassName()));
            out.add(frame);
        }
        return out;
    }

    /** The stack as text, the way Java writes it, without the causes and with at most 50 frames. */
    static String stackText(Throwable t) {
        StringBuilder sb = new StringBuilder();
        String m = message(t);
        sb.append(t.getClass().getName());
        if (!m.isEmpty()) sb.append(": ").append(m);
        StackTraceElement[] st = trace(t);
        int n = Math.min(st.length, MAX_FRAMES);
        for (int i = 0; i < n; i++) sb.append("\n\tat ").append(st[i]);
        if (st.length > n) sb.append("\n\t... ").append(st.length - n).append(" more");
        return sb.toString();
    }

    private static Map<String, Object> one(Throwable t) {
        Map<String, Object> value = new LinkedHashMap<>();
        value.put("type", typeName(t));
        String m = message(t);
        value.put("value", m.isEmpty() ? innerMessages(t) : m);
        String pkg = packageName(t);
        if (!pkg.isEmpty()) value.put("module", pkg);
        List<Map<String, Object>> stack = frames(t);
        if (!stack.isEmpty()) {
            Map<String, Object> st = new LinkedHashMap<>();
            st.put("frames", stack);
            value.put("stacktrace", st);
        }
        return value;
    }

    static Throwable cause(Throwable t) {
        try {
            return t.getCause();
        } catch (Throwable e) {
            return null;
        }
    }

    // what Reactor and the coroutines hang on an error to say where it passed: it is not another error
    private static boolean isNote(Throwable t) {
        String name = t.getClass().getName();
        return name.startsWith("reactor.core.publisher.FluxOnAssembly") || name.startsWith("kotlinx.coroutines.")
                || "#block terminated with an error".equals(rawMessage(t));
    }

    /**
     * The errors gathered in this one, the nearest Java has to a group: the suppressed ones ({@code getSuppressed()}:
     * the {@code close()} that failed too in a try-with-resources, the other tasks of a coroutine scope, Reactor's
     * {@code Exceptions.multiple}) and the next ones of an {@code SQLException}. The error itself stays the last of
     * the event, and is what groups it.
     */
    @SuppressWarnings("ReferenceEquality") // an error that is its own next one: the same object
    static List<Throwable> inner(Throwable t) {
        List<Throwable> out = new ArrayList<>();
        try {
            for (Throwable s : t.getSuppressed()) if (out.size() < MAX_VALUES && s != null && !isNote(s)) out.add(s);
        } catch (Throwable e) {
            // the app's error cannot be read: without them
        }
        Object next = ErrorDetails.read(t, "getNextException");
        while (next instanceof Throwable && next != t && !out.contains(next) && out.size() < MAX_VALUES) {
            out.add((Throwable) next);
            next = ErrorDetails.read(next, "getNextException");
        }
        return out;
    }

    /** The error and its causes, from the error to the deepest, up to {@code max}. A cycle of causes stops here. */
    static List<Throwable> chain(Throwable error, int max) {
        Set<Throwable> seen = Collections.newSetFromMap(new IdentityHashMap<>());
        List<Throwable> out = new ArrayList<>();
        for (Throwable t = error; t != null && out.size() < max && seen.add(t); t = cause(t)) out.add(t);
        return out;
    }

    /** The error's chain, from the deepest cause up to it, in Sentry's {@code exception.values} format. */
    static List<Map<String, Object>> exceptionValues(Throwable error) {
        List<Map<String, Object>> values = new ArrayList<>();
        if (error == null) {
            // captureError(null): an event without an exception would be a blank error in Fita
            Map<String, Object> value = new LinkedHashMap<>();
            value.put("type", "Error");
            value.put("value", NOTHING + " (null)");
            values.add(value);
            return values;
        }
        Set<Throwable> seen = Collections.newSetFromMap(new IdentityHashMap<>());
        for (Throwable t : chain(error, MAX_CAUSES)) {
            if (values.size() < MAX_VALUES && seen.add(t)) values.add(one(t));
            for (Throwable inner : inner(t)) if (values.size() < MAX_VALUES && seen.add(inner)) values.add(one(inner));
        }
        Collections.reverse(values);
        return values;
    }

    /**
     * An error that is a field of a log or of an event: what it is, its details, what caused it and the errors inside.
     */
    static Map<String, Object> field(Throwable t) {
        return field(t, Collections.newSetFromMap(new IdentityHashMap<>()));
    }

    private static Map<String, Object> field(Throwable t, Set<Throwable> seen) {
        seen.add(t);
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("name", typeName(t));
        out.put("message", message(t));
        out.put("stack", stackText(t));
        ErrorDetails.own(t).forEach(out::putIfAbsent);
        Throwable cause = cause(t);
        if (cause != null && seen.size() < MAX_VALUES && !seen.contains(cause)) out.put("cause", field(cause, seen));
        List<Object> errors = new ArrayList<>();
        for (Throwable inner : inner(t)) if (seen.size() < MAX_VALUES && !seen.contains(inner)) errors.add(field(inner, seen));
        if (!errors.isEmpty()) out.put("errors", errors);
        return out;
    }

    /** An event id: 32 hexadecimal characters, as Sentry asks. */
    static String eventId() {
        return UUID.randomUUID().toString().replace("-", "");
    }

    private static String nowIso() {
        return Instant.now().truncatedTo(ChronoUnit.MILLIS).toString();
    }

    /**
     * The Sentry envelope with one event: the header, the item header and the event, one per line.
     * {@code length} is the number of bytes of the event in UTF-8.
     */
    static byte[] envelope(Map<String, Object> event) {
        byte[] body = Json.writeBytes(event);
        Map<String, Object> header = new LinkedHashMap<>();
        header.put("event_id", event.get("event_id"));
        Map<String, Object> item = new LinkedHashMap<>();
        item.put("type", "event");
        item.put("length", body.length);
        return envelope(header, item, body);
    }

    /** An envelope with one item of any type; {@code header} gets the time and the SDK. */
    static byte[] envelope(Map<String, Object> header, Map<String, Object> item, byte[] body) {
        header.put("sent_at", nowIso());
        header.put("sdk", Version.sdk());
        byte[] h = Json.writeBytes(header);
        byte[] i = Json.writeBytes(item);
        byte[] out = new byte[h.length + 1 + i.length + 1 + body.length + 1];
        int p = 0;
        System.arraycopy(h, 0, out, p, h.length);
        p += h.length;
        out[p++] = '\n';
        System.arraycopy(i, 0, out, p, i.length);
        p += i.length;
        out[p++] = '\n';
        System.arraycopy(body, 0, out, p, body.length);
        p += body.length;
        out[p] = '\n';
        return out;
    }
}
