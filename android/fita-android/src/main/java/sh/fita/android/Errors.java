package sh.fita.android;

import java.util.ArrayList;
import java.util.Collections;
import java.util.IdentityHashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;

/**
 * The error in Sentry's format, which Fita's ingest reads ({@code POST /api/<n>/envelope/}).
 *
 * <p>Using their protocol, and not one of our own, is what lets the same server accept both the Sentry SDKs and
 * Fita's without two entry points.
 *
 * <p>The stack goes from the oldest frame to the newest, and the last one is where it broke (the opposite of
 * Java's order). The chain of causes ({@code getCause()}) goes from the deepest cause to the error the app saw,
 * which comes last. A Java stack only has class, method, file and line: no variables and no source code.
 */
final class Errors {
    private Errors() {}

    private static final int MAX_FRAMES = 50;
    private static final int MAX_CAUSES = 5;

    // the packages that are not the app's: Java, Android, Kotlin and the SDK itself
    private static final String[] LIBRARY = {
        "java.", "javax.", "jdk.", "sun.", "com.sun.", "kotlin.", "kotlinx.", "sh.fita.", "android.",
        "androidx.", "com.android.", "dalvik.", "libcore.", "org.apache.harmony.", "org.json.",
        "com.google.android.",
    };

    private static boolean inApp(String className) {
        if (className == null) return false;
        for (String prefix : LIBRARY) if (className.startsWith(prefix)) return false;
        return true;
    }

    /** The type name without the package, as Sentry shows it ({@code IllegalStateException}). */
    private static String typeName(Throwable t) {
        String name = t.getClass().getName();
        int dot = name.lastIndexOf('.');
        return dot >= 0 ? name.substring(dot + 1) : name;
    }

    private static String packageName(Throwable t) {
        String name = t.getClass().getName();
        int dot = name.lastIndexOf('.');
        return dot >= 0 ? name.substring(0, dot) : "";
    }

    private static String message(Throwable t) {
        try {
            String m = t.getMessage();
            return m == null ? "" : m;
        } catch (Throwable e) {
            return "";
        }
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
    private static List<Map<String, Object>> frames(Throwable t) {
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
    private static String stackText(Throwable t) {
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
        value.put("value", message(t));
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

    private static Throwable cause(Throwable t) {
        try {
            return t.getCause();
        } catch (Throwable e) {
            return null;
        }
    }

    /** The error's chain, from the deepest cause up to it, in Sentry's {@code exception.values} format. */
    static List<Map<String, Object>> exceptionValues(Throwable error) {
        List<Map<String, Object>> chain = new ArrayList<>();
        Set<Throwable> seen = Collections.newSetFromMap(new IdentityHashMap<>());
        Throwable current = error;
        while (current != null && chain.size() < MAX_CAUSES && seen.add(current)) {
            chain.add(one(current));
            current = cause(current);
        }
        Collections.reverse(chain);
        return chain;
    }

    /** An error that is a field of a log or of an event: the type, the message and the stack. */
    static Map<String, Object> field(Throwable t) {
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("name", typeName(t));
        out.put("message", message(t));
        out.put("stack", stackText(t));
        return out;
    }

    /** An event id: 32 hexadecimal characters, as Sentry asks. */
    static String eventId() {
        return UUID.randomUUID().toString().replace("-", "");
    }

    /** Who is sending: the SDK's name and version. */
    static Map<String, Object> sdk() {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("name", "fita-sh.android");
        m.put("version", Version.VALUE);
        return m;
    }

    /**
     * The Sentry envelope with one event: the header, the item header and the event, one per line.
     * {@code length} is the number of bytes of the event in UTF-8.
     */
    static byte[] envelope(Map<String, Object> event) {
        byte[] body = Json.writeBytes(event);
        Map<String, Object> header = new LinkedHashMap<>();
        header.put("event_id", event.get("event_id"));
        header.put("sent_at", Clock.iso(System.currentTimeMillis()));
        header.put("sdk", sdk());
        Map<String, Object> item = new LinkedHashMap<>();
        item.put("type", "event");
        item.put("length", body.length);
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
