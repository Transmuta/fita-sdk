package sh.fita;

import java.util.List;
import java.util.Map;
import java.util.regex.Pattern;
import java.util.stream.Collectors;
import java.util.stream.Stream;

/**
 * The error of a MySQL or MariaDB driver: its code, its number with its state, or its class. In that database, what is
 * between double quotes is a text, and not the name of a column ({@code contract/driver_text.json}, {@code items}).
 */
final class MysqlErrors {
    private MysqlErrors() {}

    private static final Pattern CLASS = Pattern.compile("my_?sql|mariadb", Pattern.CASE_INSENSITIVE);
    private static final Pattern CODE = Pattern.compile("ER_[A-Z]");
    // the folder of a driver of JavaScript, and the package of one of the JVM
    private static final Pattern STACK = Pattern.compile("[\\\\/](?:mysql2?|mariadb)[\\\\/]|(?:com\\.mysql|org\\.mariadb)\\.");
    // other drivers with a number of their own for the error, and its state
    private static final Pattern ANOTHER = Pattern.compile("(?:^|[^A-Za-z0-9_.])(?:oracle\\.jdbc|com\\.microsoft\\.sqlserver|org\\.h2|com\\.ibm\\.db2|org\\.hsqldb|org\\.apache\\.derby|com\\.sap\\.db"
            + "|org\\.firebirdsql|net\\.snowflake|org\\.sqlite)\\.");
    // how many errors, and frames of each, are looked at
    private static final int MOST = 100;

    /** Is this the error, or the fields of it? */
    static boolean isOne(Object value) {
        if (value instanceof Throwable) return Errors.chain((Throwable) value, Errors.MAX_CAUSES).stream().anyMatch(link -> isClass(link.getClass().getName()));
        if (!(value instanceof Map)) return false;
        Map<?, ?> error = (Map<?, ?>) value;
        Object code = field(error, "code");
        if (code instanceof String && CODE.matcher((String) code).lookingAt()) return true;
        String stack = error.get("stack") instanceof String ? (String) error.get("stack") : "";
        return hasNumber(error, stack) || isClass(error.get("name")) || isClass(error.get("type")) || STACK.matcher(stack).find();
    }

    /** The number with the state, which only MySQL's driver has, unless the {@code stack} is another one's. */
    private static boolean hasNumber(Map<?, ?> error, String stack) {
        return field(error, "errno") instanceof Number && field(error, "sqlState") instanceof String && !ANOTHER.matcher(stack).find();
    }

    /** Is the item about one? What the app wrote beside it repeats the same statement. */
    static boolean isIn(Map<String, ?> data) {
        try {
            if (isOne(data) || isOne(data.get("error")) || isOne(data.get("err"))) return true;
            List<?> chain = list(Redact.dig(data, new String[] {"exception", "values"}, 2));
            String classes = chain.stream().limit(MOST).flatMap(MysqlErrors::classes).collect(Collectors.joining("\n"));
            if (isClass(classes) || chain.stream().limit(MOST).anyMatch(MysqlErrors::isOne)) return true;
            // the details of the error go beside it
            return isOne(data.get("extra")) && !ANOTHER.matcher(classes).find();
        } catch (RuntimeException e) {
            return false; // a map of the app's that throws when read
        }
    }

    /** The files and the classes the error passed by. */
    private static Stream<String> classes(Object value) {
        List<?> frames = list(Redact.dig(value, new String[] {"stacktrace", "frames"}, 2));
        return frames.stream().skip(Math.max(0, frames.size() - MOST)).filter(Map.class::isInstance)
                .flatMap(frame -> Stream.of("filename", "module").map(((Map<?, ?>) frame)::get)).filter(String.class::isInstance).map(String.class::cast);
    }

    private static List<?> list(Object value) {
        return value instanceof List ? (List<?>) value : List.of();
    }

    private static Object field(Map<?, ?> error, String name) {
        Object own = error.get(name);
        return own != null ? own : error.get("error." + name);
    }

    private static boolean isClass(Object name) {
        return name instanceof String && CLASS.matcher((String) name).find();
    }
}
