package sh.fita.android;

/**
 * What the device's own database writes in Logcat of a query, for an app that sends those lines as its logs. It is not
 * in the contract, since only Android writes it: the query stays, without its values.
 *
 * <ul>
 *   <li>{@code SQLiteConnection}: {@code executeForString took 3ms - succeeded, sql="select …", bindArgs=["ana", 7],
 *       path=/data/…, result="ana"}
 *   <li>{@code SQLiteStatements} and {@code SQLiteTime}: {@code /data/…/shop.db: "select …" took 0.120 ms}
 *   <li>{@code SQLiteLog}: {@code (1) near "selct": syntax error in "selct …"}, and {@code (1555) statement aborts at 7:
 *       UNIQUE constraint failed: people.email; [insert into …]} and {@code (21) bind on a busy prepared statement: [select …]}
 * </ul>
 */
final class SqliteLog {
    private SqliteLog() {}

    private static final String BINDS = "\", bindArgs=[";
    private static final String TOOK = "\" took ";
    // what comes after the query
    private static final String[] AFTER_SQL = {BINDS, "\", path=", "\", exception=\"", TOOK};
    // what a query of one value gave back, at the end of the line
    private static final String RESULT = ", result=";
    private static final String[] BEFORE_BRACKET = {"statement aborts at ", "bind on a busy prepared statement: "};
    // how far the statement is from the sentence before it
    private static final int NEAR = 300;

    static String hide(String text, boolean mysql) {
        int from = -1;
        for (String mark : BEFORE_BRACKET) if (from < 0) from = after(text, mark);
        if (from < 0 && text.indexOf('"') < 0) return text;
        StatementValues values = new StatementValues(text, mysql);
        if (from >= 0) bracketed(text, from, values);
        else quoted(text, values);
        return values.end();
    }

    /** The query between double quotes. */
    private static void quoted(String text, StatementValues values) {
        int sql = after(text, "sql=\"");
        if (sql < 0) sql = after(text, ": syntax error in \"");
        if (sql < 0) {
            // only a whole statement, and the last thing of the text: an app also writes a JSON with one
            sql = after(text, ": \"");
            if (sql < 0) sql = after(text, " in \"");
            if (sql < 0 || !endsQuoted(text) || !new WholeStatement(text.substring(sql)).startsOne()) return;
        }
        int end = -1;
        for (String mark : AFTER_SQL) {
            int at = text.indexOf(mark, sql);
            if (at >= 0 && (end < 0 || at < end)) end = at;
        }
        // a name in the query is between double quotes too
        if (end < 0) end = text.lastIndexOf('"');
        if (end < sql) end = text.length();
        end = values.hide(sql, end, from -> text.length());
        if (text.startsWith(BINDS, end)) {
            int binds = end + BINDS.length();
            end = text.lastIndexOf("], path=");
            if (end < binds) end = text.lastIndexOf(']');
            if (end < binds) end = text.length();
            if (!text.startsWith(Redact.REDACTED, binds)) values.cover(binds, end);
        }
        int path = text.indexOf(", path=", end);
        int result = path < 0 ? -1 : text.indexOf(RESULT, path);
        if (result < 0) return;
        result += RESULT.length();
        boolean isText = text.startsWith("\"", result);
        if (isText) result++;
        int close = isText && text.endsWith("\"") && text.length() > result ? text.length() - 1 : text.length();
        if (!text.startsWith(Redact.REDACTED, result)) values.cover(result, close);
    }

    private static boolean endsQuoted(String text) {
        int end = text.length();
        while (end > 0 && DriverText.isSpace(text.charAt(end - 1))) end--;
        return text.startsWith("\"", end - 1) || (text.contains(TOOK) && text.startsWith(" ms", end - 3));
    }

    private static void bracketed(String text, int from, StatementValues values) {
        int open = text.indexOf('[', from);
        if (open >= 0 && open - from <= NEAR) values.hideUpToBracket(open + 1);
    }

    private static int after(String text, String mark) {
        int at = text.indexOf(mark);
        return at < 0 ? -1 : at + mark.length();
    }
}
