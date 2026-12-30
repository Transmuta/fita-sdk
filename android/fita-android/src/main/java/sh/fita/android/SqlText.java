package sh.fita.android;

/**
 * The SQL that Android writes in the message of a {@code SQLiteException} ({@code near "x": syntax error (code 1
 * SQLITE_ERROR): , while compiling: SELECT …}). An app that builds its SQL by joining texts has the values of the row in
 * there, so the SQL never leaves; what failed stays, and the code goes apart ({@link ErrorDetails}). The piece of the SQL
 * that SQLite quotes before it is up to {@link DriverText}, except for a token with line breaks, whose end only
 * Android's code tells. And the row that {@code SQLiteDatabase} writes when it could not insert it ({@code Error
 * inserting name=ana age=41}).
 *
 * <p>It is a single forward pass over the text, because the same message also comes in the stack, in the error that
 * wraps this one and in a log.
 */
final class SqlText {
    private SqlText() {}

    // what comes after the SQL: the stack, or the frame some makers draw around the message
    private static final String[] AFTER_SQL = {"\n\tat ", "\n\t... ", "\nCaused by: ", "\n\tSuppressed: ", "\n####"};

    private static final String ROW = "Error inserting ";

    static String clean(String text) {
        return hideRow(hide(hide(text, "while compiling: ", true, AFTER_SQL), "unrecognized token: \"", false, "\" (code", "\", while"));
    }

    /** The first column stays. The values have no quotes, and so what comes after one may be of it. */
    private static String hideRow(String text) {
        DriverText.Copy out = new DriverText.Copy(text);
        for (int i = text.indexOf(ROW), at; i >= 0; i = text.indexOf(ROW, at)) {
            int column = i + ROW.length();
            at = column;
            while (at < text.length() && StatementWords.isWordChar(text.charAt(at))) at++;
            if (at == column || !text.startsWith("=", at)) continue;
            int end = first(text, at + 1, AFTER_SQL);
            if (end < 0) end = text.length();
            if (end > at + 1) out.hide(at + 1, end);
            at = end;
        }
        return out.end();
    }

    /**
     * Hides what is between {@code start} and the first of {@code ends}, each time. {@code toTheEnd}: without any of the
     * ends, what is left of the text is hidden.
     */
    private static String hide(String text, String start, boolean toTheEnd, String... ends) {
        DriverText.Copy out = new DriverText.Copy(text);
        for (int i = text.indexOf(start), end; i >= 0; i = text.indexOf(start, end)) {
            int value = i + start.length();
            end = first(text, value, ends);
            if (end < 0 && !toTheEnd) break;
            if (end < 0) end = text.length();
            out.hide(value, end);
        }
        return out.end();
    }

    /** Where the first of {@code ends} is from {@code from} on, or -1. */
    private static int first(String text, int from, String... ends) {
        for (int i = from; i < text.length(); i++) {
            for (String end : ends) if (text.charAt(i) == end.charAt(0) && text.startsWith(end, i)) return i;
        }
        return -1;
    }
}
