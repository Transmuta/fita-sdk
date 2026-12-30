package sh.fita;

import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * The values the app wrote by hand in the statements of a text, which go: what is between single quotes, between
 * {@code $$} or {@code $tag$}, and a number. Between double quotes there is the name of a column, or the value of who
 * mixed them up; in MySQL there is always a value, and so there is where the name of the table is between backticks.
 */
final class StatementValues {
    private static final String WIDE = StatementStart.WIDE;
    // the pieces of a statement: what opens a value, a placeholder, a number, and the words, whose digits stay
    private static final Pattern PIECE = Pattern.compile("['\"\\[\\]{]|\\\\[nrt]"
            + "|\\$(?:[A-Za-z_" + WIDE + "][A-Za-z0-9_" + WIDE + "]*)?\\$|[$?:][0-9]+|#?\\.?[0-9]"
            + "|[A-Za-z_$@#" + WIDE + "][$@#A-Za-z0-9_" + WIDE + "]*(?:\\.[0-9][A-Za-z0-9_]*)?");
    private static final String SPACE = "[" + StatementStart.SPACES + "]";
    // the list or the object with the parameters: ["ana", 7]. A name of SQL Server is between brackets too, and starts
    // with a letter
    private static final Pattern PARAMETERS = Pattern.compile("\\[" + SPACE + "{0,20}(?:\\\\?[\"'`]|[0-9\\[{(<~%#-]|(?i:nil|null|none|true|false)"
            + StatementStart.WORD_END + ")|\\{" + SPACE + "{0,20}\\\\?[\"']");
    // what may be before a list whose values have no quotes: … = ? args: [ana, 41]
    private static final Pattern LABEL = Pattern.compile("[^A-Za-z0-9_](?i:args|bindArgs|arguments|params|parameters|bindings)"
            + SPACE + "{0,2}(?::|=>?)?" + SPACE + "{0,2}\\z");
    private static final int LABEL_SIZE = 24;
    /** The mark of a parameter: {@code ?}, {@code $1}, {@code %s}, {@code %(name)s}, {@code :name}, {@code @name}. */
    static final Pattern PLACEHOLDER = Pattern.compile("\\?|\\$[0-9]|%[sS]|%\\([A-Za-z0-9_]|[" + StatementStart.SPACES + "(=,]:[A-Za-z]|@[A-Za-z0-9_]");
    /** What comes before the name of a table. */
    static final Pattern TABLE = Pattern.compile("(?<![A-Za-z0-9_])(?i:from|into|update|join|table)" + StatementStart.GAP);

    private static final Pattern UPDATED = Pattern.compile(StatementStart.UPDATE_WORDS);

    /** Where a value that never closes ends. */
    interface Unclosed {
        int end(int from);
    }

    private final String text;
    private final boolean mysql;
    private final StatementStart.Next table;
    private final Matcher updated;
    private final StatementStart.Next placeholder;
    private final List<int[]> hidden = new ArrayList<>();
    // in the statement being read, is what is between double quotes a text?
    private boolean texts;

    StatementValues(String text, boolean mysql) {
        this.text = text;
        this.mysql = mysql;
        table = new StatementStart.Next(TABLE, text);
        updated = UPDATED.matcher(text);
        placeholder = new StatementStart.Next(PLACEHOLDER, text);
    }

    /** The text without the values. What one rule hid, another may cover again, and it never comes back. */
    String end() {
        hidden.sort(Comparator.comparingInt(range -> range[0]));
        DriverText.Copy out = new DriverText.Copy(text);
        int from = 0;
        int to = 0;
        for (int[] range : hidden) {
            if (range[0] >= to) {
                if (to > 0) out.hide(from, to);
                from = range[0];
            }
            to = Math.max(to, range[1]);
        }
        if (to > 0) out.hide(from, to);
        return out.end();
    }

    void cover(int from, int to) {
        if (to > from) hidden.add(new int[] {from, to});
    }

    /** Hides the values up to {@code to}, and says where it stopped: a value may go past it. */
    int hide(int from, int to, Unclosed unclosed) {
        readQuotes(from, to, false);
        return hide(from, to, unclosed, false, -1);
    }

    /** The same, up to the bracket that closes the one the statement is in. */
    int hideInBracket(int from, Unclosed unclosed) {
        readQuotes(from, text.length(), false);
        return hide(from, text.length(), unclosed, true, -1);
    }

    /**
     * The same, in the log of a query that starts at {@code start}, with its parameters written after it, and how long it
     * took. {@code orm}: it is one that writes its values between double quotes, unless its names are.
     */
    int hideLogged(int from, int to, int start, boolean orm) {
        readQuotes(start, to, orm);
        return hide(from, to, open -> text.length(), false, start);
    }

    /** Is what is between double quotes a text? The name of the first table, from {@code start} on, says it. */
    private void readQuotes(int start, int to, boolean orm) {
        texts = mysql;
        if (mysql) return;
        int at = table.from(start);
        char quote = at < to ? quoteAt(text, table.end()) : 0;
        // update or ignore `people`: the words between are not the name
        if (at < to && updated.region(at, text.length()).lookingAt() && quoteAt(text, updated.end()) == '`') quote = '`';
        texts = quote == '`' || (orm && quote != '"');
    }

    /** The character at {@code at}, or the one after a backslash there, or 0 at the end of the text. */
    static char quoteAt(String text, int at) {
        int quote = text.startsWith("\\", at) ? at + 1 : at;
        return quote < text.length() ? text.charAt(quote) : 0;
    }

    /** {@code start}: where the query of a log starts, or -1. */
    private int hide(int from, int to, Unclosed unclosed, boolean bracket, int start) {
        boolean log = start >= 0;
        Matcher pieces = PIECE.matcher(text);
        Matcher parameters = log ? PARAMETERS.matcher(text) : null;
        int depth = 1;
        int at = from;
        while (at <= text.length() && pieces.find(at) && pieces.start() < to) {
            int open = pieces.start();
            at = pieces.end();
            char c = text.charAt(open);
            if (c == '[' || c == '{') {
                if (log && ((open > 0 && DriverText.isSpace(text.charAt(open - 1)) && parameters.region(open, text.length()).lookingAt())
                        || (c == '[' && isLabelled(open, start)))) {
                    at = parameters(at);
                } else if (c == '[') depth++;
            } else if (c == ']') {
                if (--depth == 0 && bracket) return at;
            } else if (c == '\'' || c == '"') at = quoted(open, unclosed);
            else if (c == '$' && at - open > 1 && text.charAt(at - 1) == '$') {
                int close = text.indexOf(text.substring(open, at), at);
                at = close < 0 ? unclosed.end(at) : close + at - open;
                cover(open, at);
            } else {
                // of a[1:3], the 3 is a number, and :3 is a placeholder
                boolean slice = c == ':' && open > from && isInValue(text.charAt(open - 1));
                int number = c == '#' || slice ? open + 1 : open;
                if (!slice && !isNumber(number)) continue;
                int took = log && !slice ? tookEnd(text, number) : number;
                at = took > number ? took : numberEnd(number);
                if (took == number) cover(number, at);
            }
        }
        return Math.max(to, at);
    }

    /** Is the name of the parameters right before {@code open}, in a query with the mark of one? */
    private boolean isLabelled(int open, int start) {
        return LABEL.matcher(text.substring(Math.max(start, open - LABEL_SIZE), open)).find() && placeholder.from(start) < open;
    }

    /**
     * Hides the parameters that open right before {@code from}, up to what closes the last of them in the line, or in the
     * text for a list written in more than one. Past the end of the statement too: what looks like one may be in a
     * parameter.
     */
    private int parameters(int from) {
        char close = text.charAt(from - 1) == '[' ? ']' : '}';
        int line = text.length();
        if (from < line && !DriverText.isSpace(text.charAt(from))) line = DriverText.lineEnd(text, from);
        int end = line - 1;
        while (end >= from && text.charAt(end) != close) end--;
        if (end < from) end = line;
        cover(from, end);
        return Math.min(end + 1, text.length());
    }

    /** Hides the value of the quote at {@code open}, and says what comes after it. */
    private int quoted(int open, Unclosed unclosed) {
        int from = open + 1;
        char quote = text.charAt(open);
        boolean isText = quote == '\'' || texts;
        // in a text shown as code, both quotes have a backslash before
        boolean escaped = quote == '"' && open > 0 && text.charAt(open - 1) == '\\';
        int end = !escaped ? isText ? valueEnd(from, quote) : text.indexOf('"', from) : isText ? escapedEnd(open) : beforeBars(text.indexOf("\\\"", from), from);
        if (end < 0) end = text.length();
        if (end == text.length()) {
            // the quote that ends a text shown as code, with nothing after it
            if (onlySigns(from)) return end;
            end = unclosed.end(from);
        }
        if (isText || end - from > DriverText.SHORT || !DriverText.isName(text, from, end)) cover(from, end);
        while (escaped && text.startsWith("\\", end)) end++;
        return end < text.length() && text.charAt(end) == quote ? end + 1 : end;
    }

    /** In a JSON, a quote of the value has more backslashes than the one that ends it. */
    private int escapedEnd(int open) {
        int mark = open;
        while (mark > 0 && text.charAt(mark - 1) == '\\') mark--;
        int past = ObjectText.closingQuote(text, mark, open);
        return past < 0 ? past : past - (open + 1 - mark);
    }

    private int beforeBars(int end, int from) {
        int at = end;
        while (at > from && text.charAt(at - 1) == '\\') at--;
        return at;
    }

    /** {@code ''} and {@code \'} are part of the value, and so is a quote before a letter ({@code 'O'Brien'}). */
    private int valueEnd(int from, char quote) {
        if (isEscapeMark(text, from, quote)) return from + 1;
        int at = from;
        while (at < text.length()) {
            char c = text.charAt(at);
            boolean more = at + 1 < text.length();
            if (c == '\\' || (c == quote && more && text.charAt(at + 1) == quote)) at += 2;
            else if (c != quote || (more && isInValue(text.charAt(at + 1)))) at++;
            else return at;
        }
        return text.length();
    }

    private static final Pattern AFTER_ESCAPE = Pattern.compile("(?:^|[^A-Za-z0-9_$])(?i:escape)" + StatementStart.MAYBE + "\\z");

    /** {@code like '%a%' escape '\'}: right after that word, the backslash is the whole value, and escapes no quote. */
    static boolean isEscapeMark(String text, int from, char quote) {
        return from + 1 < text.length() && text.charAt(from) == '\\' && text.charAt(from + 1) == quote
                && (from + 2 == text.length() || text.charAt(from + 2) != quote)
                && AFTER_ESCAPE.matcher(text.substring(Math.max(0, from - 50), from - 1)).find();
    }

    private boolean onlySigns(int from) {
        for (int i = from; i < text.length(); i++) if (isInValue(text.charAt(i))) return false;
        return true;
    }

    /** Is there a digit at {@code at}, or a dot and a digit? */
    private boolean isNumber(int at) {
        int digit = text.startsWith(".", at) ? at + 1 : at;
        return digit < text.length() && DriverText.isDigit(text.charAt(digit));
    }

    /** The end of the number at {@code at}: {@code 1.5}, {@code 0xFF}, {@code 1e-5}. */
    private int numberEnd(int at) {
        int end = at + 1;
        while (end < text.length() && (isWord(text.charAt(end)) || text.charAt(end) == '.')) end++;
        boolean exponent = "eE".indexOf(text.charAt(end - 1)) >= 0 && !text.regionMatches(true, at, "0x", 0, 2);
        if (!exponent || end + 1 >= text.length() || "+-".indexOf(text.charAt(end)) < 0 || !DriverText.isDigit(text.charAt(end + 1))) return end;
        return digitsEnd(text, end + 1);
    }

    /** The end of how long something took ({@code 0.5ms}, {@code 12µs}), or {@code at} itself. */
    static int tookEnd(String text, int at) {
        int end = digitsEnd(text, at);
        if (end == at) return at;
        if (text.startsWith(".", end) && digitsEnd(text, end + 1) > end + 1) end = digitsEnd(text, end + 1);
        if (text.startsWith("ms", end)) end += 2;
        else {
            if (end < text.length() && "u\u00b5\u03bcn".indexOf(text.charAt(end)) >= 0) end++;
            if (!text.startsWith("s", end)) return at;
            end++;
        }
        return end < text.length() && isInValue(text.charAt(end)) ? at : end;
    }

    private static int digitsEnd(String text, int at) {
        int end = at;
        while (end < text.length() && DriverText.isDigit(text.charAt(end))) end++;
        return end;
    }

    static boolean isWord(char c) {
        return DriverText.isLetter(c) || DriverText.isDigit(c);
    }

    /** What a quote is part of the value before. */
    static boolean isInValue(char c) {
        return isWord(c) || (c >= '\u0080' && !DriverText.isSpace(c));
    }
}
