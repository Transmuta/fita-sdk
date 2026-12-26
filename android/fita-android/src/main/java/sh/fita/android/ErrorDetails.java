package sh.fita.android;

import android.system.ErrnoException;
import android.system.OsConstants;
import java.lang.reflect.Method;
import java.lang.reflect.Modifier;
import java.sql.SQLException;
import java.util.ArrayDeque;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashMap;
import java.util.IdentityHashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * What an error says besides its type, message and stack ({@code contract/error_details.json}): the code of the
 * system ({@code ECONNREFUSED}), of SQLite ({@code SQLITE_CONSTRAINT_UNIQUE}), or the one the app or a library put on its
 * own error ({@code getStatusCode}).
 *
 * <p>A closed list, and never everything on the error: an HTTP client also puts the whole response there. What is of
 * Android is read directly; the rest, by the name of the getter, which R8 may have changed (and then it is left out).
 */
final class ErrorDetails {
    private ErrorDetails() {}

    static final int MAX_TEXT = 200;
    static final int MAX_ERRORS = 10;
    static final List<String> NAMES = Collections.unmodifiableList(Arrays.asList(
            "code", "errno", "syscall", "hostname", "address", "port", "status", "statusCode", "severity", "sqlState",
            "schema", "table", "column", "constraint"));

    // getStatusCode -> statusCode
    private static final Map<String, String> GETTERS = new HashMap<>();

    static {
        for (String name : NAMES) GETTERS.put("get" + name.substring(0, 1).toUpperCase(Locale.ROOT) + name.substring(1), name);
    }

    // what SQLite says at the end of the message; before Android 8, only the number
    private static final Pattern SQLITE = Pattern.compile("\\(code ([0-9]{1,9})(?: ([A-Z_]{1,60}))?");

    // only what is a text or a number: an enum counts by its name
    private static void put(Map<String, Object> out, String name, Object value) {
        Object v = value instanceof Enum ? ((Enum<?>) value).name() : value;
        if (v instanceof String && !((String) v).isEmpty()) v = Text.cut((String) v, MAX_TEXT);
        else if (!(v instanceof Number) || !Json.finite(((Number) v).doubleValue())) return;
        if (!out.containsKey(name)) out.put(name, v);
    }

    /** The details on this error alone, by name. */
    static Map<String, Object> own(Throwable error) {
        Map<String, Object> out = new LinkedHashMap<>();
        if (error instanceof ErrnoException) system((ErrnoException) error, out);
        else if (error instanceof android.database.SQLException) sqlite(Errors.message(error), out);
        else if (error instanceof SQLException) jdbc((SQLException) error, out);
        else getters(error, out);
        return out;
    }

    private static void system(ErrnoException error, Map<String, Object> out) {
        put(out, "code", OsConstants.errnoName(error.errno));
        put(out, "errno", error.errno);
        String message = Errors.message(error); // connect failed: ECONNREFUSED (Connection refused)
        int end = message.indexOf(" failed: ");
        if (end > 0) put(out, "syscall", message.substring(0, end));
    }

    static void sqlite(String message, Map<String, Object> out) {
        Matcher m = SQLITE.matcher(message);
        if (!m.find()) return;
        put(out, "code", m.group(2));
        put(out, "errno", Integer.parseInt(m.group(1)));
    }

    private static void jdbc(SQLException error, Map<String, Object> out) {
        // some drivers have a number of their own for the error; the others, only the state
        int number = error.getErrorCode();
        put(out, number != 0 ? "sqlState" : "code", error.getSQLState());
        if (number != 0) put(out, "errno", number);
    }

    // a getter is app code, and may throw
    private static void getters(Throwable error, Map<String, Object> out) {
        Object last = null;
        for (Method m : error.getClass().getMethods()) {
            String getter = m.getName();
            boolean code = getter.equals("getErrorCode");
            String name = GETTERS.get(getter);
            // Retrofit's HttpException has the status in code()
            if (getter.equals("code")) name = Errors.typeName(error).endsWith("HttpException") ? "statusCode" : "code";
            if ((name == null && !code) || m.getParameterTypes().length > 0 || m.getReturnType() == void.class
                    || Modifier.isStatic(m.getModifiers())) continue;
            Object value;
            try {
                m.setAccessible(true); // a public getter of a class that is not
                value = m.invoke(error);
            } catch (Exception | LinkageError e) {
                continue;
            }
            if (code) last = value;
            else put(out, name, value);
        }
        put(out, "code", last);
    }

    /**
     * The details of the error and of what caused it, by name: the closest to the error the app saw wins. The errors
     * inside come after the cause: a {@code close()} that failed too is not why the query failed.
     */
    static Map<String, Object> of(Throwable error) {
        Map<String, Object> out = new LinkedHashMap<>();
        Set<Throwable> seen = Collections.newSetFromMap(new IdentityHashMap<>());
        ArrayDeque<Throwable> waiting = new ArrayDeque<>();
        waiting.add(error);
        while (!waiting.isEmpty() && seen.size() < MAX_ERRORS) {
            Throwable t = waiting.poll();
            if (!seen.add(t)) continue;
            for (Map.Entry<String, Object> e : own(t).entrySet()) put(out, e.getKey(), e.getValue());
            Throwable cause = Errors.cause(t);
            if (cause != null) waiting.addFirst(cause);
            waiting.addAll(Errors.inner(t));
        }
        return out;
    }
}
