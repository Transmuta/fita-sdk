package sh.fita;

import java.util.List;
import java.util.Locale;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * What the libraries of the JVM log beside a query, beyond the contract: the parameters and the rows of MyBatis, the rows
 * of jOOQ and the entities of Hibernate, which are the whole text. The ones with something after the value are with the
 * sentences, in {@link DriverText}, and the statements in {@link QueryLog}.
 */
final class JvmLogs {
    private JvmLogs() {}

    // MyBatis, whose logger is the app's mapper: ==> Parameters: ana@example.com(String), 41(Integer), and <==  Row: 1, ana
    private static final Pattern MYBATIS = Pattern.compile("(?:=+>|<=+) {1,20}(?:Parameters|Row): ");
    // jOOQ, one log for each line of the table: "    : |   1|ana@example.com|"
    private static final Pattern JOOQ = Pattern.compile(" {20,30}: \\|");
    // Hibernate, when it saves: com.shop.User{id=1, email=ana@example.com}
    private static final Pattern ENTITY = Pattern.compile("(?:[A-Za-z0-9_$]{1,100}\\.){1,20}[A-Za-z0-9_$]{1,100}\\{");
    // where the entities go, by how the name starts: the second is the one of Hibernate 7
    private static final List<String> LOGGERS = List.of("org.hibernate.internal.util.entityprinter", "org.hibernate.orm.core");

    /** {@code isQuery}: the logger's name says that it only has queries, and what goes with them. */
    static String hide(String text, boolean isQuery) {
        if (text.isEmpty() || "=< ".indexOf(text.charAt(0)) >= 0) return after(MYBATIS, after(JOOQ, text, "|"), "");
        return isQuery && text.endsWith("}") ? after(ENTITY, text, "}") : text;
    }

    private static String after(Pattern start, String text, String end) {
        Matcher m = start.matcher(text);
        if (!m.lookingAt()) return text;
        int to = text.endsWith(end) ? text.length() - end.length() : text.length();
        return to > m.end() ? text.substring(0, m.end()) + Redact.REDACTED + text.substring(to) : text;
    }

    /** Is this the name of a logger of an ORM's queries, the ones of the contract or of the JVM? */
    static boolean isQueryLogger(Object name) {
        if (QueryLog.isLogger(name)) return true;
        return name instanceof String && LOGGERS.contains(((String) name).toLowerCase(Locale.ROOT));
    }
}
