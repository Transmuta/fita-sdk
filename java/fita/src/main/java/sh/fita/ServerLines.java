package sh.fita;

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
    // how far a sentence goes before its value
    private static final int SENTENCE = 2000;

    static String hide(String text) {
        DriverText.Seeker s = new DriverText.Seeker(text);
        DriverText.Copy out = new DriverText.Copy(text);
        for (int line = s.seekBreak(0); line < text.length(); line = s.seekBreak(line + 1)) {
            int value = value(text, afterBreak(text, line));
            // the sentence stays when its value is already gone: it says the constraint's columns
            if (value < 0 || hiddenAlready(text, value, s.seekBreak(value))) continue;
            int end = s.seekBreak(value);
            while (end < text.length() && !isAnother(text, afterBreak(text, end))) end = s.seekBreak(end + 1);
            out.hide(value, end);
            line = end - 1;
        }
        return out.end();
    }

    /** In a text shown as code, the line break is a backslash and an {@code n}. */
    private static int afterBreak(String text, int at) {
        return text.charAt(at) == '\n' ? at + 1 : at + 2;
    }

    /** What comes after the label of the line that starts at {@code at}, or -1. */
    private static int value(String text, int at) {
        for (String label : LABELS) {
            if (text.startsWith(label, at) && text.startsWith(":  ", at + label.length())) return at + label.length() + 3;
        }
        for (String label : NUMBERED) {
            if (!text.startsWith(label, at)) continue;
            int end = numberOfLine(text, at + label.length());
            if (end > at + label.length() && text.startsWith(": ", end)) return end + 2;
        }
        return -1;
    }

    /** After a space and the number of a line, which may be hidden as one of a statement's, or {@code at} itself. */
    private static int numberOfLine(String text, int at) {
        return text.startsWith(" " + Redact.REDACTED, at) ? at + 1 + Redact.REDACTED.length() : number(text, at);
    }

    /** After a space and up to nine digits, or {@code at} itself. */
    private static int number(String text, int at) {
        if (!text.startsWith(" ", at)) return at;
        int end = at + 1;
        while (end < text.length() && end < at + 10 && DriverText.isDigit(text.charAt(end))) end++;
        return end == at + 1 ? at : end;
    }

    private static boolean hiddenAlready(String text, int from, int lineEnd) {
        if (text.startsWith(Redact.REDACTED, from)) return true;
        int end = Math.min(lineEnd, from + SENTENCE);
        return isIn(text, ")=([redacted]", from, end) || isIn(text, "contains ([redacted]", from, end);
    }

    private static boolean isIn(String text, String mark, int from, int end) {
        for (int i = from; i <= end - mark.length(); i++) if (text.startsWith(mark, i)) return true;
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
