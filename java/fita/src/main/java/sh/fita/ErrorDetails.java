package sh.fita;

import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Method;
import java.lang.reflect.Modifier;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Collections;
import java.util.IdentityHashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;

/**
 * What an error says besides its type, message and stack ({@code contract/error_details.json}): the code and the
 * names that the database drivers and the HTTP clients put on it ({@code 23505} and the constraint that was broken).
 *
 * <p>A closed list, and never everything on the error: a driver also puts the row's values there (the detail of
 * Postgres), and an HTTP client, the whole response. They are read by the name of the getter, with no dependency on
 * any driver: {@code getSQLState} and {@code getErrorCode} of an {@code SQLException}, and, in Postgres's,
 * {@code getServerErrorMessage}, which has the constraint, the table and the column.
 */
final class ErrorDetails {
    private ErrorDetails() {}

    static final int MAX_TEXT = 200;
    static final int MAX_ERRORS = 10;
    static final List<String> NAMES = List.of(
            "code", "errno", "syscall", "hostname", "address", "port", "status", "statusCode", "severity", "sqlState",
            "schema", "table", "column", "constraint");

    // the getters of a class are looked up once: an app in trouble throws the same error thousands of times
    private static final ClassValue<Map<String, Method>> GETTERS = new ClassValue<Map<String, Method>>() {
        @Override
        protected Map<String, Method> computeValue(Class<?> type) {
            Map<String, Method> out = new LinkedHashMap<>();
            for (Method m : type.getMethods()) {
                if (m.getParameterCount() > 0 || m.getReturnType() == void.class || Modifier.isStatic(m.getModifiers())) continue;
                Method known = out.get(m.getName());
                // an override with a narrower type comes twice: the most specific one is the real method
                if (known == null || known.getReturnType().isAssignableFrom(m.getReturnType())) out.put(m.getName(), m);
            }
            return out;
        }
    };

    /** What the getter of this name gives, or {@code null}. A getter is app code, and may throw. */
    static Object read(Object from, String getter) {
        Method m = GETTERS.get(from.getClass()).get(getter);
        if (m == null) return null;
        try {
            return m.invoke(from);
        } catch (IllegalAccessException e) {
            return readHidden(from, m);
        } catch (InvocationTargetException | RuntimeException e) {
            return null;
        }
    }

    // a public getter of a class that is not public (an error private to a package)
    private static Object readHidden(Object from, Method m) {
        try {
            m.setAccessible(true);
            return m.invoke(from);
        } catch (Exception | LinkageError e) {
            return null; // in a module that does not open it
        }
    }

    // only what is a text or a number: an enum counts by its name
    private static Object plain(Object value) {
        Object v = value instanceof Enum ? ((Enum<?>) value).name() : value;
        if (v instanceof String && !((String) v).isEmpty()) return Text.cut((String) v, MAX_TEXT);
        if (v instanceof Number && Double.isFinite(((Number) v).doubleValue())) return v;
        return null;
    }

    private static void put(Map<String, Object> out, String name, Object value) {
        Object v = plain(value);
        if (v != null) out.putIfAbsent(name, v);
    }

    /** The details on this error alone, by name. */
    static Map<String, Object> own(Throwable error) {
        Map<String, Object> out = new LinkedHashMap<>();
        Object state = plain(first(error, "getSQLState", "getSqlState"));
        Object number = read(error, "getErrorCode");
        if (state != null) {
            // MySQL and Oracle have a number of their own for the error; Postgres, only the state
            boolean own = number instanceof Number && ((Number) number).longValue() != 0;
            put(out, own ? "sqlState" : "code", state);
            if (own) put(out, "errno", number);
        }
        for (String name : NAMES) put(out, name, read(error, "get" + name.substring(0, 1).toUpperCase(Locale.ROOT) + name.substring(1)));
        if (state == null && !Integer.valueOf(0).equals(number)) put(out, "code", number); // 0: a driver without a number
        // Spring's status is an object with the number inside, and the AWS SDK's getter has no "get"
        Object status = first(error, "getStatusCode", "statusCode");
        if (status != null && !(status instanceof Number)) status = read(status, "value");
        put(out, "statusCode", status);
        Object server = server(error);
        if (server != null) {
            for (String name : new String[] {"severity", "schema", "table", "column", "constraint"}) {
                put(out, name, read(server, "get" + name.substring(0, 1).toUpperCase(Locale.ROOT) + name.substring(1)));
            }
        }
        return out;
    }

    private static Object first(Object from, String... getters) {
        for (String getter : getters) {
            Object v = read(from, getter);
            if (v != null) return v;
        }
        return null;
    }

    // what the Postgres server said, in its driver's error
    private static Object server(Throwable error) {
        return read(error, "getServerErrorMessage");
    }

    /**
     * The values of the row this driver's error carries, for its message and those of the errors around it: the driver
     * writes the detail in the language of the machine.
     */
    static List<String> rowValues(Throwable error) {
        List<String> out = new ArrayList<>();
        Object server = server(error);
        if (server == null) return out;
        for (String getter : new String[] {"getDetail", "getWhere", "getInternalQuery"}) {
            Object v = read(server, getter);
            if (v instanceof String && !((String) v).isEmpty()) out.add((String) v);
        }
        return out;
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
            own(t).forEach(out::putIfAbsent);
            Throwable cause = Errors.cause(t);
            if (cause != null) waiting.addFirst(cause);
            waiting.addAll(Errors.inner(t));
        }
        return out;
    }
}
