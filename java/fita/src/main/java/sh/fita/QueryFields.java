package sh.fita;

import java.util.ArrayList;
import java.util.Collection;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * The query and its parameters in fields of their own ({@code contract/driver_text.json}, {@code items_about}), and the
 * same in an object the app turned into text ({@code query_logs_about}):
 * {@code {"query":"select … = ?","bindings":["ana"],"time":0.5}}.
 */
final class QueryFields {
    private QueryFields() {}

    // instance is the row, in what Sequelize gives its logger
    private static final List<String> BINDS = List.of("params", "parameters", "binds", "bind", "bindings", "args", "values", "replacements", "instance");
    private static final List<String> QUERIES = List.of("sql", "query", "statement", "raw");
    private static final String SPACE = "[" + StatementStart.SPACES + "]";
    private static final Pattern MAY_BE = Pattern.compile("(?i:sql|query|statement|raw)");
    private static final Pattern FIELD = Pattern.compile("(?:^|[" + StatementStart.SPACES + ",{(\\[])(\\\\*+[\"'])?(?:((?i:" + String.join("|", QUERIES) + "))|(?i:" + String.join("|", BINDS)
            + "))(\\\\*+[\"'])?" + SPACE + "{0,4}(?:=>|:)" + SPACE + "{0,20}(\\\\*+[\"'`]|[\\[{]|-?[0-9][A-Za-z0-9_.]*+)");

    /** Is the field the one with the parameters of a query? */
    static boolean isBind(String name) {
        return BINDS.contains(name.toLowerCase(Locale.ROOT));
    }

    /** Is the field the one with the query? */
    static boolean isQuery(String name) {
        return QUERIES.contains(name.toLowerCase(Locale.ROOT));
    }

    /** The piece of a query alone ({@code where}, in what Sequelize gives its logger), without its values. */
    static String hidePiece(String text) {
        return hideValues(text, false);
    }

    private static String hideValues(String text, boolean mysql) {
        StatementValues values = new StatementValues(text, mysql);
        values.hide(0, text.length(), from -> text.length());
        return values.end();
    }

    /**
     * Do the fields have a query, with its parameters beside it? Sequelize's second argument has them alone, and is known
     * by its two flags.
     */
    static boolean hasQuery(Map<String, ?> fields) {
        if (fields.get("plain") instanceof Boolean && fields.get("raw") instanceof Boolean) return true;
        for (Map.Entry<String, ?> field : fields.entrySet()) {
            if (field.getValue() instanceof CharSequence && isQuery(field.getKey()) && QueryLog.isStatement(Text.of(field.getValue()), isGorm(fields))) return true;
        }
        return false;
    }

    /** What GORM gives a structured logger: {@code {duration=0.387ms, rows=2, sql=…}}. */
    static boolean isGorm(Map<String, ?> fields) {
        return fields.get("sql") instanceof CharSequence && fields.containsKey("rows") && fields.containsKey("duration");
    }

    /** Is the message a query that waits for its parameters? Laravel's {@code select … where "email" = ?}. */
    static boolean waitsForParameters(Object message) {
        if (!(message instanceof CharSequence)) return false;
        String text = Text.of(message);
        return StatementValues.PLACEHOLDER.matcher(text).find() && QueryLog.isStatement(text, false);
    }

    /** Is the field one with the parameters of the query in the message? They are numbered, or in a list. */
    static boolean isListed(String name, Object value) {
        if (isNumber(name)) return true;
        if (!name.equalsIgnoreCase("context") || value == null) return false;
        if (value instanceof Collection || value.getClass().isArray()) return true;
        if (!(value instanceof Map)) return false;
        for (Object key : ((Map<?, ?>) value).keySet()) if (!isNumber(String.valueOf(key))) return false;
        return true;
    }

    private static boolean isNumber(String name) {
        if (name.isEmpty() || name.length() > 9) return false;
        for (int i = 0; i < name.length(); i++) if (!DriverText.isDigit(name.charAt(i))) return false;
        return true;
    }

    /**
     * An object with a query, turned into text. The query stays without its values, and the parameters go. With no
     * statement in it, the text is the app's.
     */
    static String hide(String text, boolean mysql, StatementText.Sentences sentences) {
        // knex's has a rule of its own
        if ((text.indexOf('{') < 0 && text.indexOf('[') < 0) || !MAY_BE.matcher(text).find() || text.contains("__knexQueryUid")) return text;
        StatementStart statements = new StatementStart(text);
        StatementText.AfterSentence sentence = sentences == null ? (from, to) -> false : sentences.in(text);
        // the values, each one with where it starts, where it ends and 1 when it is a query
        List<int[]> values = new ArrayList<>();
        boolean found = false;
        Matcher m = FIELD.matcher(text);
        for (int at = 0, last = 0; at <= text.length() && m.find(at); ) {
            at = m.end();
            boolean query = m.start(2) >= 0;
            int from = !isMark(text.charAt(at - 1)) ? m.start(4) : at;
            if (!same(m.group(1), m.group(3)) || text.startsWith(Redact.REDACTED, at - 1)) continue;
            boolean quoted = "\"'`".indexOf(text.charAt(at - 1)) >= 0;
            if (query && !(quoted && statements.isAt(at))) continue;
            int end = at;
            if (quoted) {
                int past = ObjectText.closingQuote(text, m.start(4), at - 1);
                end = past < 0 ? text.length() : past - (at - m.start(4));
            } else if (from == at) {
                int past = ObjectText.closingBracket(text, at - 1);
                end = "]}".indexOf(text.charAt(past - 1)) >= 0 ? past - 1 : past;
            }
            if (query && sentence.test(last, m.start())) break;
            found |= query;
            values.add(new int[] {from, end, query ? 1 : 0});
            last = end;
            at = Math.max(at, end);
        }
        return found ? without(text, values, mysql) : text;
    }

    private static boolean isMark(char c) {
        return "\"'`[{".indexOf(c) >= 0;
    }

    private static boolean same(String open, String close) {
        return open == null ? close == null : open.equals(close);
    }

    private static String without(String text, List<int[]> values, boolean mysql) {
        StringBuilder out = new StringBuilder(text.length());
        int done = 0;
        for (int[] range : values) {
            // each one on its own: a quote that never closes would be looked for in the rest of the text, for each of them
            String value = text.substring(range[0], range[1]);
            out.append(text, done, range[0]).append(range[2] == 1 ? hideValues(value, mysql) : value.isBlank() ? value : Redact.REDACTED);
            done = range[1];
        }
        return out.append(text, done, text.length()).toString();
    }
}
