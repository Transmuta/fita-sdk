package sh.fita.android;

/**
 * The lines the Postgres server adds to its message, as {@code psql}, its log and most drivers write them
 * ({@code DETAIL:  Key (email)=(…)}, with two spaces, and {@code LINE 1: select …}), in the languages of the server
 * Fita's customers use. The rule is in {@code contract/driver_text.json}, at the end of {@code rows_about}.
 */
final class ServerLines {
    private ServerLines() {}

    private static final String[] LABELS = {
        "DETAIL", "DETALHE", "DETALLE", "CONTEXT", "CONTEXTO", "QUERY", "CONSULTA", "STATEMENT", "COMANDO", "SENTENCIA",
    };
    private static final String[] NUMBERED = {"LINE", "LINHA", "LINEA", "LÍNEA"};
    private static final String NO_NUMBER = " " + Redact.REDACTED;
    // what DriverText's sentences leave
    private static final String[] HIDDEN = {")=(" + Redact.REDACTED, "contains (" + Redact.REDACTED};
    // how far a sentence goes before its value
    private static final int SENTENCE = 2000;

    static String hide(String text) {
        DriverText.Copy out = new DriverText.Copy(text);
        DriverText.Seeker s = new DriverText.Seeker(text);
        for (int line = s.lineEnd(0); line < text.length(); ) {
            int next = afterBreak(text, line);
            int value = value(text, next);
            int end = s.lineEnd(value < 0 ? next : value);
            // the sentence stays when its value is already gone: it says the constraint's columns
            if (value < 0 || hiddenAlready(s, value, end)) {
                line = end;
                continue;
            }
            while (end < text.length() && !isAnother(text, afterBreak(text, end))) end = s.lineEnd(afterBreak(text, end));
            out.hide(value, end);
            line = end;
        }
        return out.end();
    }

    private static int afterBreak(String text, int at) {
        return text.charAt(at) == '\n' ? at + 1 : at + DriverText.WRITTEN_BREAK.length();
    }

    /** What comes after the label of the line that starts at {@code at}, or -1. */
    private static int value(String text, int at) {
        // almost no line of a text starts with one of these letters
        if (at == text.length() || "DCQSL".indexOf(text.charAt(at)) < 0) return -1;
        for (String label : LABELS) {
            if (text.startsWith(label, at) && text.startsWith(":  ", at + label.length())) return at + label.length() + 3;
        }
        for (String label : NUMBERED) {
            if (!text.startsWith(label, at)) continue;
            int from = at + label.length();
            // the number may be hidden already, with the ones of the statement before it
            int end = text.startsWith(NO_NUMBER, from) ? from + NO_NUMBER.length() : number(text, from);
            if (end > from && text.startsWith(": ", end)) return end + 2;
        }
        return -1;
    }

    /** After a space and up to nine digits, or {@code at} itself. */
    private static int number(String text, int at) {
        if (!text.startsWith(" ", at)) return at;
        int end = at + 1;
        while (end < text.length() && end < at + 10 && text.charAt(end) >= '0' && text.charAt(end) <= '9') end++;
        return end == at + 1 ? at : end;
    }

    private static boolean hiddenAlready(DriverText.Seeker s, int value, int lineEnd) {
        if (s.text.startsWith(Redact.REDACTED, value)) return true;
        int end = Math.min(lineEnd, value + SENTENCE);
        for (String hidden : HIDDEN) if (s.seek(hidden, value) + hidden.length() <= end) return true;
        return false;
    }

    /** Is the line at {@code at} another one of the server's, a library's, or the stack? */
    private static boolean isAnother(String text, int at) {
        if (text.startsWith("[", at) || text.startsWith("(", at) || text.startsWith("Caused by: ", at)) return true;
        int end = at;
        while (end < text.length() && (text.charAt(end) == ' ' || text.charAt(end) == '\t')) end++;
        if (end > at) return text.startsWith("at ", end) || text.startsWith("... ", end);
        while (end < text.length() && isCapital(text.charAt(end))) end++;
        return end - at >= 4 && end - at <= 12 && text.startsWith(": ", number(text, end));
    }

    private static boolean isCapital(char c) {
        return (c >= 'A' && c <= 'Z') || "ÇÃÉÍ".indexOf(c) >= 0;
    }
}
