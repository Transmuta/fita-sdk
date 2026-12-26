package sh.fita.android;

/**
 * The SQL that Android writes in the message of a {@code SQLiteException} ({@code near "x": syntax error (code 1
 * SQLITE_ERROR): , while compiling: SELECT …}). An app that builds its SQL by joining texts has the values of the row in
 * there, so the SQL never leaves; what failed stays, and the code goes apart ({@link ErrorDetails}). The piece of the SQL
 * that SQLite quotes stays only when it is a name ({@code near "FORM"}): {@code 'ana@example.com'} is a value.
 *
 * <p>It is a single forward pass over the text, because the same message also comes in the stack, in the error that
 * wraps this one and in a log.
 */
final class SqlText {
    private SqlText() {}

    // what comes after the SQL: the stack, or the frame some makers draw around the message
    private static final String[] AFTER_SQL = {"\n\tat ", "\n\t... ", "\nCaused by: ", "\n\tSuppressed: ", "\n####"};

    static String clean(String text) {
        String out = hide(text, "while compiling: ", false, true, AFTER_SQL);
        out = hide(out, "unrecognized token: \"", true, true, "\" (code", "\", while", "\"\n");
        return hide(out, "near \"", true, false, "\": syntax error");
    }

    /**
     * Hides what is between {@code start} and the first of {@code ends}, each time. {@code names}: a name in there
     * stays. {@code toTheEnd}: without any of the ends, what is left of the text is hidden.
     */
    private static String hide(String text, String start, boolean names, boolean toTheEnd, String... ends) {
        StringBuilder out = null;
        int from = 0;
        for (int i = text.indexOf(start); i >= 0; i = text.indexOf(start, from)) {
            int value = i + start.length();
            int end = first(text, value, ends);
            if (end < 0) {
                if (!toTheEnd) break;
                end = text.length();
            }
            if (out == null) out = new StringBuilder(text.length());
            out.append(text, from, value).append(names && isName(text, value, end) ? text.substring(value, end) : Redact.REDACTED);
            from = end;
        }
        return out == null ? text : out.append(text, from, text.length()).toString();
    }

    private static boolean isName(String text, int from, int to) {
        if (from < to && Character.isDigit(text.charAt(from))) return false;
        for (int i = from; i < to; i++) if (!ObjectText.isName(text.charAt(i))) return false;
        return true;
    }

    /** Where the first of {@code ends} is from {@code from} on, or -1. */
    private static int first(String text, int from, String... ends) {
        for (int i = from; i < text.length(); i++) {
            for (String end : ends) if (text.charAt(i) == end.charAt(0) && text.startsWith(end, i)) return i;
        }
        return -1;
    }
}
