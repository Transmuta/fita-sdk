package sh.fita.android;

/**
 * Hides the values the app wrote by hand in the statements of a text: what is between quotes, between {@code $$} and
 * the numbers. What {@code contract/driver_text.json} calls a value is in {@code statements_about}, and what the log of a
 * query has besides them, in {@code query_logs_about}.
 */
final class StatementValues {
    /** Where a value that never closes ends. */
    interface Unclosed {
        int end(int from);
    }

    // a list of parameters starts with one of these, or with one of the words
    private static final String FIRST_PARAMETER = "\"'`[{(<~%#-";
    private static final String[] FIRST_WORDS = {"nil", "null", "none", "true", "false"};
    // and one of bare words comes after one of these
    private static final String[] NAMES = {"args", "bindArgs", "arguments", "params", "parameters", "bindings"};
    private static final int BLANKS = 20;
    private static final String ESCAPE = "escape";

    private final String text;
    private final boolean mysql;
    private final DriverText.Copy out;
    private final QueryTable table;
    private final Ahead placeholders;
    // is what is between double quotes a text, in the statement being read?
    private boolean areTexts;

    /** In {@code mysql}, what is between double quotes is a text, and never a name. */
    StatementValues(String text, boolean mysql) {
        this.text = text;
        this.mysql = mysql;
        out = new DriverText.Copy(text);
        table = new QueryTable(text);
        placeholders = new Ahead(from -> nextPlaceholder(text, from));
    }

    /** A query, or a piece of one, alone and without its values. */
    static String hideIn(String piece, boolean mysql) {
        StatementValues values = new StatementValues(piece, mysql);
        values.hide(0, piece.length(), from -> piece.length());
        return values.end();
    }

    /** The text without the values. */
    String end() {
        return out.end();
    }

    /** Hides the ones from {@code from} to {@code to}, and says where the last one ended, if it was further. */
    int hide(int from, int to, Unclosed unclosed) {
        return hide(from, to, unclosed, false, from, false, false);
    }

    /**
     * The same in the log of the query that starts at {@code start}, which has its parameters after it, and how long it
     * took. {@code texts} is when the ORM writes its values between double quotes, unless the table's name is.
     */
    int hideLog(int start, int from, int to, boolean texts) {
        return hide(from, to, value -> text.length(), false, start, true, texts);
    }

    /** Hides all of it. */
    void cover(int from, int to) {
        if (to > from) out.hide(from, to);
    }

    /** Hides the ones up to the bracket that closes the one before {@code from}, and says where that is. */
    int hideUpToBracket(int from) {
        return hide(from, text.length(), this::lastBracket, true, from, false, false);
    }

    private int hide(int from, int to, Unclosed unclosed, boolean bracket, int start, boolean log, boolean texts) {
        char opener = mysql ? '\0' : table.openerOf(start, to);
        areTexts = mysql || opener == '`' || (texts && opener != '"');
        int depth = 1;
        int at = from;
        while (at < to) {
            char c = text.charAt(at);
            // most of a list of values
            if (c == ' ' || c == ',') {
                at++;
                continue;
            }
            if (DriverText.isDigit(c)) {
                at = log && tookEnd(at) > 0 ? tookEnd(at) : hideNumber(at);
                continue;
            }
            if (log && (c == '[' || c == '{')) {
                boolean named = c == '[' && isNamed(start, at);
                if (named || isParameters(at)) {
                    at = hideParameters(at + 1, named);
                    continue;
                }
            }
            if (c == ']' && --depth == 0 && bracket) return at + 1;
            if (c == '[') depth++;
            if (c == '\'' || c == '"') at = hideQuoted(at, unclosed);
            else if (c == '#' && isNumber(at + 1)) at++; // and the number is next
            else if (isNumber(at)) at = hideNumber(at);
            else if (c == '$' || c == '?' || c == ':') at = afterSign(from, at, unclosed);
            else if (isWord(c)) at = wordEnd(at);
            else at += c == '\\' && at + 1 < text.length() && StatementStart.isBreakLetter(text.charAt(at + 1)) ? 2 : 1;
        }
        return at;
    }

    // ----- between quotes -----

    /** Hides the value of the quote at {@code open}, and says where what comes after it is. */
    private int hideQuoted(int open, Unclosed unclosed) {
        int from = open + 1;
        char quote = text.charAt(open);
        boolean value = quote == '\'' || areTexts;
        boolean escaped = quote == '"' && open > 0 && text.charAt(open - 1) == '\\';
        int end = escaped ? escapedEnd(open, value) : value ? valueEnd(from, quote) : text.indexOf('"', from);
        if (end < 0 || end == text.length()) {
            // the quote that ends an inspect, with nothing after it
            if (!hasValue(from)) return text.length();
            end = unclosed.end(from);
        }
        if (end > from && (value || end - from > DriverText.SHORT || !DriverText.isName(text, from, end))) out.hide(from, end);
        while (escaped && end < text.length() && text.charAt(end) == '\\') end++;
        return end < text.length() && text.charAt(end) == quote ? end + 1 : end;
    }

    /** The backslash of the {@code \"} that closes the one at {@code open}, or -1. */
    private int escapedEnd(int open, boolean value) {
        int from = open + 1;
        if (value) {
            // in a JSON, a quote of the value has more backslashes than the one that ends it
            int mark = open;
            while (mark > 0 && text.charAt(mark - 1) == '\\') mark--;
            int past = ObjectText.closingQuote(text, mark, open);
            return past < 0 ? -1 : past - (from - mark);
        }
        int end = text.indexOf("\\\"", from);
        while (end > from && text.charAt(end - 1) == '\\') end--;
        return end;
    }

    /** The quote that closes the value, or -1: {@code ''} and {@code \'} are part of it. */
    private int valueEnd(int from, char quote) {
        if (isEscapeMark(from, quote)) return from + 1;
        int at = from;
        while (at < text.length()) {
            char c = text.charAt(at);
            if (c == '\\' || (c == quote && at + 1 < text.length() && text.charAt(at + 1) == quote)) at += 2;
            // in 'O'Brien', which nobody escaped, the quote is part of it too
            else if (c == quote && closes(text, at)) return at;
            else at++;
        }
        return -1;
    }

    /** {@code like '%a%' escape '\'}: right after that word, the backslash is the whole value, and escapes no quote. */
    private boolean isEscapeMark(int from, char quote) {
        if (!text.startsWith("\\" + quote, from) || (from + 2 < text.length() && text.charAt(from + 2) == quote)) return false;
        int at = from - 1;
        for (int i = 0; i < BLANKS && at > 0; i++) {
            if (DriverText.isSpace(text.charAt(at - 1))) at--;
            else if (at > 1 && text.charAt(at - 2) == '\\' && StatementWords.isBreakLetter((char) (text.charAt(at - 1) | 0x20))) at -= 2;
            else break;
        }
        int word = at - ESCAPE.length();
        return word >= 0 && text.regionMatches(true, word, ESCAPE, 0, ESCAPE.length())
                && (word == 0 || (text.charAt(word - 1) != '$' && !StatementWords.isWordChar(text.charAt(word - 1))));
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
        return DriverText.isLetter(c) || DriverText.isDigit(c) || (c >= 0x80 && !DriverText.isSpace(c));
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

    // ----- the parameters of a log -----

    /**
     * Does the bracket at {@code at} open the parameters? {@code  [["email", "ana"]]}, {@code  ["ana", 7]}, {@code
     * {"bindings": […]}}. A name of SQL Server is between brackets too, and starts with a letter ({@code from [users]}):
     * a list of bare words, as {@code List.toString} writes, only is one after {@code args: }.
     */
    private boolean isParameters(int at) {
        if (at == 0 || !DriverText.isSpace(text.charAt(at - 1))) return false;
        boolean list = text.charAt(at) == '[';
        int first = at + 1;
        while (first < text.length() && first <= at + BLANKS && DriverText.isSpace(text.charAt(first))) first++;
        if (first == text.length()) return false;
        char c = text.charAt(first);
        if (!list) return c == '"' || c == '\'' || (c == '\\' && (text.startsWith("\"", first + 1) || text.startsWith("'", first + 1)));
        if (DriverText.isDigit(c) || FIRST_PARAMETER.indexOf(c) >= 0) return true;
        if (c == '\\' && first + 1 < text.length()) return "\"'`".indexOf(text.charAt(first + 1)) >= 0;
        for (String word : FIRST_WORDS) {
            int end = first + word.length();
            if (text.regionMatches(true, first, word, 0, word.length())
                    && (end == text.length() || !StatementWords.isWordChar(text.charAt(end)))) return true;
        }
        return false;
    }

    /**
     * Is {@code args: } or {@code bindArgs=} right before the list, after a query with the mark of a parameter? What an
     * app writes with what the callback of Room gives it, and the values have no quotes.
     */
    private boolean isNamed(int start, int at) {
        int end = blanksBefore(start, at);
        if (text.startsWith("=>", end - 2)) end -= 2;
        else if (end > start && (text.charAt(end - 1) == ':' || text.charAt(end - 1) == '=')) end--;
        end = blanksBefore(start, end);
        for (String name : NAMES) {
            int from = end - name.length();
            if (from > start && text.regionMatches(true, from, name, 0, name.length()) && !StatementWords.isWordChar(text.charAt(from - 1))) {
                return placeholders.next(start) < at;
            }
        }
        return false;
    }

    /** Before the spaces that end at {@code at}, two at most. */
    private int blanksBefore(int start, int at) {
        int from = at;
        while (from > start && from > at - 2 && DriverText.isSpace(text.charAt(from - 1))) from--;
        return from;
    }

    /** The mark of a parameter: {@code ?}, {@code $1}, {@code %s}, {@code %(name)s}, {@code :name}, {@code @name}. */
    static int nextPlaceholder(String text, int from) {
        for (int at = from; at < text.length(); at++) {
            char c = text.charAt(at);
            char next = at + 1 < text.length() ? text.charAt(at + 1) : '\0';
            if (c == '?' || (c == '$' && DriverText.isDigit(next)) || (c == '@' && StatementWords.isWordChar(next))) return at;
            if (c == '%' && ((next | 0x20) == 's' || (next == '(' && at + 2 < text.length() && StatementWords.isWordChar(text.charAt(at + 2))))) return at;
            boolean opens = c == '(' || c == '=' || c == ',' || DriverText.isSpace(c);
            if (opens && next == ':' && at + 2 < text.length() && text.charAt(at + 2) != '_' && DriverText.isLetter(text.charAt(at + 2))) return at;
        }
        return text.length();
    }

    /**
     * Hides the parameters that start at {@code from}, up to what closes the last of them in the line, or in the text for
     * ones that go over many. Past the end of the statement too: what looks like one may be in a parameter.
     */
    private int hideParameters(int from, boolean named) {
        int line = from < text.length() && DriverText.isSpace(text.charAt(from)) ? -1 : text.indexOf('\n', from);
        if (line < 0) line = text.length();
        int end = line - 1;
        char close = text.charAt(from - 1) == '[' ? ']' : '}';
        while (end >= from && text.charAt(end) != close) end--;
        if (end < from) end = named ? lastCloser(close, from) : line;
        cover(from, end);
        return Math.min(end + 1, text.length());
    }

    /** For a list whose values were not escaped: one with a line break in it takes the bracket to another line. */
    private int lastCloser(char close, int from) {
        int end = text.lastIndexOf(close);
        return end < from ? text.length() : end;
    }

    /** After how long the query took ({@code 5ms}, {@code 1.2s}), which is not a value, or -1. */
    private int tookEnd(int at) {
        int end = digitsEnd(at);
        if (end < text.length() && text.charAt(end) == '.' && digitsEnd(end + 1) > end + 1) end = digitsEnd(end + 1);
        if (end < text.length() && "u\u00b5\u03bcmn".indexOf(text.charAt(end)) >= 0) end++;
        if (end == text.length() || text.charAt(end) != 's') return -1;
        return closes(text, end) ? end + 1 : -1;
    }

    private int digitsEnd(int from) {
        int end = from;
        while (end < text.length() && DriverText.isDigit(text.charAt(end))) end++;
        return end;
    }

    // ----- numbers, placeholders and words -----

    /** After {@code $1}, {@code ?1} and {@code :1}, which stay, and after a text between {@code $tag$}, which does not. */
    private int afterSign(int from, int at, Unclosed unclosed) {
        char c = text.charAt(at);
        int digits = digitsEnd(at + 1);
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
            int digits = digitsEnd(end + 1);
            if (digits > end + 1 && (text.charAt(end) == '-' || text.charAt(end) == '+')) end = digits;
        }
        out.hide(at, end);
        return end;
    }

    private static boolean isAscii(char c) {
        return c < 0x80 && isInValue(c);
    }
}
