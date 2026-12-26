package sh.fita;

/**
 * What a database driver writes of the row in the message of its error, and that never leaves the app. Postgres sends
 * the values in the detail ({@code Detail: Key (email)=(ana@example.com) already exists.}), its driver puts it in the
 * message, and Spring and Hibernate repeat that message in theirs and in the log. The driver's batch error carries the
 * whole SQL, with the values, and MySQL quotes the repeated one.
 *
 * <p>The error's code and the name of the constraint, which say what happened, go apart ({@link ErrorDetails}). It is
 * a single forward pass over a text that comes from outside, with no regular expression.
 */
final class DriverText {
    private DriverText() {}

    // the line of the detail and that of the context ("Where"), in the languages of the Postgres driver
    private static final String[] VALUE_LINES = {
        "Detail", "Where", "Detalhe", "Onde", "Wobei", "Détail", "Où", "Dettaglio", "Dove", "Szczegóły", "Gdzie", "Kde",
        "Подробности", "Где", "Подробност", "Където", "Detalji", "Gde", "Ayrıntı", "詳細", "場所", "详细", "在位置",
    };
    // what comes after them: another line of the driver, the stack, or what Hibernate and Spring add
    private static final String[] AFTER_LINE = {
        "\n  Hint: ", "\n  Position: ", "\n\tat ", "\n\t... ", "\nCaused by: ", "\n\tSuppressed: ", "] [", "; nested exception is ",
    };
    private static final String[] AFTER_KEY = {") already exists", ") is not present", ") is still referenced", ") conflicts with"};

    /**
     * The text without the values of the row. {@code cut}: the text was cut, and the end of the driver's phrase may be
     * in the part that is missing.
     */
    static String clean(String text, boolean cut) {
        String out = text;
        if (out.indexOf('\n') >= 0) out = withoutLines(out);
        // the same detail in a text without the line breaks, or in a line of the server's own log
        out = hide(out, "Key (", ")=(", true, AFTER_KEY);
        out = hide(out, "Failing row contains (", "", true, ").");
        out = hide(out, "Duplicate entry '", "", cut, "' for key");
        out = hide(out, "Batch entry ", " ", cut, " was aborted");
        return hide(out, "バッチ ", " ", cut, " はアボートしました");
    }

    private static String withoutLines(String text) {
        StringBuilder out = null;
        int from = 0;
        for (int line = text.indexOf('\n'); line >= 0; line = text.indexOf('\n', line + 1)) {
            if (!isValueLine(text, line + 1)) continue;
            if (out == null) out = new StringBuilder(text.length());
            out.append(text, from, line > from && text.charAt(line - 1) == '\r' ? line - 1 : line);
            int end = first(text, line + 1, AFTER_LINE);
            from = end < 0 ? text.length() : end;
            line = from - 1;
        }
        return out == null ? text : out.append(text, from, text.length()).toString();
    }

    private static boolean isValueLine(String text, int line) {
        int at = line;
        while (at < text.length() && text.charAt(at) == ' ') at++;
        if (at == line) return false; // the driver indents its lines
        for (String label : VALUE_LINES) {
            if (!text.startsWith(label, at)) continue;
            int end = at + label.length();
            // French writes the colon after a space, and Chinese has its own
            if (end < text.length() && text.charAt(end) == ' ') end++;
            if (end < text.length() && (text.charAt(end) == ':' || text.charAt(end) == '：')) return true;
        }
        return false;
    }

    /**
     * Hides what is between the {@code open} that follows {@code start} and the first of {@code ends}, each time.
     * {@code toTheEnd}: without any of the ends, what is left of the text is hidden.
     */
    private static String hide(String text, String start, String open, boolean toTheEnd, String... ends) {
        StringBuilder out = null;
        int from = 0;
        for (int i = text.indexOf(start); i >= 0; i = text.indexOf(start, from)) {
            int value = text.indexOf(open, i + start.length());
            if (value < 0) break;
            value += open.length();
            int end = first(text, value, ends);
            if (end < 0) {
                if (!toTheEnd) break;
                end = text.length();
            }
            if (out == null) out = new StringBuilder(text.length());
            out.append(text, from, value).append(Redact.REDACTED);
            from = end;
        }
        return out == null ? text : out.append(text, from, text.length()).toString();
    }

    /** Where the first of {@code ends} is from {@code from} on, or -1. */
    private static int first(String text, int from, String... ends) {
        for (int i = from; i < text.length(); i++) {
            for (String end : ends) if (text.charAt(i) == end.charAt(0) && text.startsWith(end, i)) return i;
        }
        return -1;
    }
}
