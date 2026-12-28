package sh.fita.android;

/**
 * Hides the values the app wrote by hand in the statements of a text: what is between quotes, between {@code $$} and
 * the numbers. What {@code contract/driver_text.json} calls a value is in {@code statements_about}.
 */
final class StatementValues {
    /** Where a value that never closes ends. */
    interface Unclosed {
        int end(int from);
    }

    private final String text;
    private final DriverText.Copy out;

    StatementValues(String text) {
        this.text = text;
        out = new DriverText.Copy(text);
    }

    /** The text without the values. */
    String end() {
        return out.end();
    }

    /** Hides the ones from {@code from} to {@code to}, and says where the last one ended, if it was further. */
    int hide(int from, int to, Unclosed unclosed) {
        return hide(from, to, unclosed, false);
    }

    /** Hides the ones up to the bracket that closes the one before {@code from}, and says where that is. */
    int hideUpToBracket(int from) {
        return hide(from, text.length(), this::lastBracket, true);
    }

    private int hide(int from, int to, Unclosed unclosed, boolean bracket) {
        int depth = 1;
        for (int at = from; at < to; ) {
            char c = text.charAt(at);
            // most of a list of values
            if (c == ' ' || c == ',') {
                at++;
                continue;
            }
            if (DriverText.isDigit(c)) {
                at = hideNumber(at);
                continue;
            }
            if (c == ']' && --depth == 0 && bracket) return at + 1;
            if (c == '[') depth++;
            if (c == '\'' || c == '"') at = hideQuoted(at, unclosed);
            else if (isNumber(c == '#' ? at + 1 : at)) at = hideNumber(c == '#' ? at + 1 : at);
            else if (c == '$' || c == '?' || c == ':') at = afterSign(from, at, unclosed);
            else if (isWord(c)) at = wordEnd(at);
            else at += c == '\\' && at + 1 < text.length() && StatementStart.isBreakLetter(text.charAt(at + 1)) ? 2 : 1;
        }
        return Math.max(to, out.done());
    }

    // ----- between quotes -----

    /** Hides the value of the quote at {@code open}, and says where what comes after it is. */
    private int hideQuoted(int open, Unclosed unclosed) {
        int from = open + 1;
        boolean single = text.charAt(open) == '\'';
        int end = single ? singleEnd(from) : text.indexOf(open > 0 && text.charAt(open - 1) == '\\' ? "\\\"" : "\"", from);
        if (end < 0) {
            // the quote that ends an inspect, with nothing after it
            if (!hasValue(from)) return text.length();
            end = unclosed.end(from);
        }
        if (end > from && (single || end - from > DriverText.SHORT || !DriverText.isName(text, from, end))) out.hide(from, end);
        if (text.startsWith("\\\"", end)) end++;
        return end < text.length() && text.charAt(end) == text.charAt(open) ? end + 1 : end;
    }

    /** The quote that closes the value between single ones, or -1: {@code ''} and {@code \'} are part of it. */
    private int singleEnd(int from) {
        int at = from;
        while (at < text.length()) {
            char c = text.charAt(at);
            if (c == '\\' || (c == '\'' && text.startsWith("'", at + 1))) at += 2;
            // in 'O'Brien', which nobody escaped, the quote is part of it too
            else if (c == '\'' && closes(text, at)) return at;
            else at++;
        }
        return -1;
    }

    private boolean hasValue(int from) {
        for (int at = from; at < text.length(); at++) if (isInValue(text.charAt(at))) return true;
        return false;
    }

    /** Does the quote at {@code at} close the value? */
    static boolean closes(String text, int at) {
        return at + 1 >= text.length() || !isInValue(text.charAt(at + 1));
    }

    static boolean isInValue(char c) {
        return c >= 0x80 || DriverText.isLetter(c) || DriverText.isDigit(c);
    }

    /** For a quote that never closes: the statement goes up to the last bracket, and what the database said stays. */
    private int lastBracket(int from) {
        // in a text that was cut, the bracket may be the value's
        if (text.endsWith("…")) return text.length();
        int at = text.lastIndexOf("]; ");
        if (at < from) at = text.lastIndexOf(']');
        boolean hidden = text.startsWith(Redact.REDACTED, from) && at == from + Redact.REDACTED.length() - 1;
        return at < from || hidden ? text.length() : at;
    }

    // ----- numbers, placeholders and words -----

    /** After {@code $1}, {@code ?1} and {@code :1}, which stay, and after a text between {@code $tag$}, which does not. */
    private int afterSign(int from, int at, Unclosed unclosed) {
        char c = text.charAt(at);
        int digits = at + 1;
        while (digits < text.length() && DriverText.isDigit(text.charAt(digits))) digits++;
        if (digits > at + 1) {
            boolean slice = c == ':' && at > from && isInValue(text.charAt(at - 1)); // a[1:3]
            return slice ? hideNumber(at + 1) : digits;
        }
        if (c != '$') return at + 1;
        int end = tagEnd(at);
        if (end < 0) end = wordEnd(at);
        if (end == at + 1 || text.charAt(end - 1) != '$') return end;
        String tag = text.substring(at, end);
        int close = text.indexOf(tag, end);
        close = close < 0 ? unclosed.end(end) : close + tag.length();
        out.hide(at, close);
        return close;
    }

    /** After the {@code $tag$} at {@code at}, or -1. */
    private int tagEnd(int at) {
        int end = at + 1;
        while (end < text.length() && isInValue(text.charAt(end))) end++;
        return end < text.length() && text.charAt(end) == '$' ? end + 1 : -1;
    }

    private static boolean isWord(char c) {
        return c == '$' || c == '@' || c == '#' || isInValue(c);
    }

    /** After the word at {@code at}, with the digits of {@code t.1a}: they are of its name. */
    private int wordEnd(int at) {
        int end = at + 1;
        while (end < text.length() && isWord(text.charAt(end))) end++;
        if (end + 1 >= text.length() || text.charAt(end) != '.' || !DriverText.isDigit(text.charAt(end + 1))) return end;
        for (end += 2; end < text.length() && isAscii(text.charAt(end)); ) end++;
        return end;
    }

    /** A digit, or a dot and one. */
    private boolean isNumber(int at) {
        if (at == text.length()) return false;
        char c = text.charAt(at);
        return DriverText.isDigit(c) || (c == '.' && at + 1 < text.length() && DriverText.isDigit(text.charAt(at + 1)));
    }

    /** {@code 1.5}, {@code 0xFF}, {@code 1e-5}. */
    private int hideNumber(int at) {
        int end = at + 1;
        while (end < text.length() && (text.charAt(end) == '.' || isAscii(text.charAt(end)))) end++;
        if ((text.charAt(end - 1) | 0x20) == 'e' && !text.regionMatches(true, at, "0x", 0, 2)) {
            int digits = end + 1;
            while (digits < text.length() && DriverText.isDigit(text.charAt(digits))) digits++;
            if (digits > end + 1 && (text.charAt(end) == '-' || text.charAt(end) == '+')) end = digits;
        }
        out.hide(at, end);
        return end;
    }

    private static boolean isAscii(char c) {
        return c < 0x80 && isInValue(c);
    }
}
