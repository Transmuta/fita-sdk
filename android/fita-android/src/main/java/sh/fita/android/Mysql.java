package sh.fita.android;

import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.regex.Pattern;

/**
 * What says that a text or an error is of MySQL or MariaDB, where what is between double quotes is a text, and in the
 * other databases, a name ({@code contract/driver_text.json}, {@code statements_about} and {@code items_about}).
 */
final class Mysql {
    private Mysql() {}

    // with no \b and no \w: Android's count other alphabets as letters
    private static final String START = "(?:^|[^A-Za-z0-9_])";
    private static final String STATE = "[A-Za-z0-9_]{5}";
    private static final Pattern TEXT = Pattern.compile(
            "error in your SQL syntax|my_?sql|mariadb|" + START + "(?:error [0-9]{4} \\(" + STATE + "\\)|SQLSTATE\\[" + STATE
                    + "\\]: [^\\n:]{1,100}: [1-9][0-9]{3} |SQLSTATE\\[42S[0-9]{2}\\]|ER_[A-Z]{2,30}_|Unknown column '|Duplicate entry ')",
            Pattern.CASE_INSENSITIVE);
    // the other databases with double quotes around a name, whose driver may write one of the codes too
    private static final Pattern OTHER = Pattern.compile("\\[Microsoft\\]|(?:^|[^A-Za-z0-9_])ORA-[0-9]");
    private static final Pattern CLASS = Pattern.compile("my_?sql|mariadb", Pattern.CASE_INSENSITIVE);
    private static final Pattern CODE = Pattern.compile("ER_[A-Z]");
    private static final Pattern PATH = Pattern.compile("[\\\\/](?:mysql2?|mariadb)[\\\\/]");

    /** Does the text say so? Only looked for in one with double quotes: in the others it changes nothing. */
    static boolean is(String text) {
        return text.indexOf('"') >= 0 && TEXT.matcher(text).find() && !OTHER.matcher(text).find();
    }

    /** Is it the error of its driver: its code, its number with its state, or its class? */
    static boolean isError(Map<?, ?> error) {
        Object code = detail(error, "code");
        if (code instanceof String && CODE.matcher((String) code).lookingAt()) return true;
        if (detail(error, "errno") instanceof Number && detail(error, "sqlState") instanceof String) return true;
        Object stack = error.get("stack");
        return isClass(error.get("name")) || isClass(error.get("type")) || (stack instanceof String && PATH.matcher((String) stack).find());
    }

    private static Object detail(Map<?, ?> error, String name) {
        Object value = error.get(name);
        return value != null ? value : error.get("error." + name);
    }

    private static boolean isClass(Object name) {
        return name instanceof String && CLASS.matcher((String) name).find();
    }

    /** Is the item about one of its errors? What the app wrote beside it repeats the same statement. */
    static boolean isItem(Map<String, ?> data) {
        if (isOne(data) || isOne(data.get("error")) || isOne(data.get("err")) || isOne(data.get("extra"))) return true;
        for (Object value : list(data.get("exception"), "values")) {
            if (isOne(value)) return true;
            if (!(value instanceof Map)) continue;
            for (Object frame : list(((Map<?, ?>) value).get("stacktrace"), "frames")) {
                if (frame instanceof Map && (isClass(((Map<?, ?>) frame).get("filename")) || isClass(((Map<?, ?>) frame).get("module")))) return true;
            }
        }
        return false;
    }

    private static boolean isOne(Object value) {
        if (value instanceof Throwable) return isClass(value.getClass().getName()) || isError(ErrorDetails.own((Throwable) value));
        return value instanceof Map && isError((Map<?, ?>) value);
    }

    private static List<?> list(Object holder, String name) {
        Object value = holder instanceof Map ? ((Map<?, ?>) holder).get(name) : null;
        return value instanceof List ? (List<?>) value : Collections.emptyList();
    }
}
