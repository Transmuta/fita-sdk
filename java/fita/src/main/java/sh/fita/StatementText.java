package sh.fita;

import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * The statement a library repeats in its error, or in a log beside it, with the values the app wrote in it by hand:
 * the statement stays, and its values do not ({@code contract/driver_text.json}, {@code statements}). A value is what is
 * between single quotes, between {@code $$} or {@code $tag$}, and a number; between double quotes there is the name of a
 * column, or the value of who mixed them up.
 */
final class StatementText {
    // What comes before a statement, and what may come after it
    private static final String[][] WRITTEN = {
        {"[SQL: ", "]\n", "]\\n"}, // SQLAlchemy
        {"Failed query: ", "\nparams: ", "\\nparams: "}, // Drizzle
        {"### SQL: ", "\n###", "\\n###"}, // MyBatis
        {":\n"}, // Ruby's sqlite3
        {":\\n"},
    };
    private static final String DASH = " - ";
    // the first line of the stack, or another one: what the driver said ends before it
    private static final Pattern FRAME = Pattern.compile("(?:\\n|\\\\n)[" + StatementStart.SPACES + "]{1,20}at ");
    // a database that did not understand the statement repeats it from the word that is wrong
    private static final Pattern NEAR = Pattern.compile("(?= - )[^\\n'\"]{2,250} near \\\\?['\"]([A-Za-z_]{0,100})");
    private static final Pattern FIRST_WORD = Pattern.compile(
            "(?i:insert|replace|merge|update|delete|with|call|create|alter|select)(?=[" + StatementStart.SPACES + "]|\\\\[nrtNRT])");
    // the pieces of a statement: what opens a value, a placeholder, a number, and the words, whose digits stay
    private static final Pattern PIECE = Pattern.compile("['\"\\[\\]]|\\\\[nrt]"
            + "|\\$(?:[A-Za-z_\\x{80}-\\x{10FFFF}][" + StatementStart.IN_VALUE + "]*)?\\$|[$?:][0-9]+|#?\\.?[0-9]"
            + "|[A-Za-z_$@#\\x{80}-\\x{10FFFF}][$@#" + StatementStart.IN_VALUE + "]*(?:\\.[0-9][A-Za-z0-9_]*)?");
    // the texts of Hibernate that have the error in a bracket, and the statement in the next one
    private static final Pattern HIBERNATE = Pattern.compile("executing SQL \\[|(?i:could not (?:prepare|execute|extract)) [A-Za-z ]{1,30}\\[");

    // Hibernate's Expecting a mutation query, but found `select …`, in 7 also between single quotes
    private static final String FOUND = " query, but found ";

    /** Where a value that never closes ends. */
    private interface Unclosed {
        int end(int from);
    }

    private final String text;
    private final boolean cut;
    private final DriverText.Copy out;
    private final StatementStart statements;
    private final Unclosed toTheEnd;

    private StatementText(String text, boolean cut) {
        this.text = text;
        this.cut = cut || text.endsWith("…");
        out = new DriverText.Copy(text);
        statements = new StatementStart(text);
        toTheEnd = from -> text.length();
    }

    static String hide(String text, boolean cut) {
        String out = text;
        for (String[] written : WRITTEN) {
            if (out.contains(written[0])) out = new StatementText(out, cut).written(written);
        }
        if (out.contains(FOUND)) out = found(out, cut);
        if (out.contains(DASH)) out = new StatementText(out, cut).beforeDash();
        return out.indexOf('[') >= 0 ? new StatementText(out, cut).inBrackets() : out;
    }

    /**
     * Beyond the contract: the statement Hibernate found in place of another kind, up to the last quote before the
     * stack. The quote around it is not doubled inside, so the statement is read apart from the rest.
     */
    private static String found(String text, boolean cut) {
        StringBuilder out = new StringBuilder(text.length());
        Matcher frames = FRAME.matcher(text);
        int done = 0;
        for (int i = text.indexOf(FOUND); i >= 0; i = text.indexOf(FOUND, Math.max(done, i + 1))) {
            int open = i + FOUND.length();
            if (open == text.length() || "`'".indexOf(text.charAt(open)) < 0) continue;
            int stack = StatementStart.find(frames, open, text.length());
            int end = stack - 1;
            while (end > open && text.charAt(end) != text.charAt(open)) end--;
            if (end == open) end = stack;
            StatementText statement = new StatementText(text.substring(open + 1, end), cut);
            statement.hideIn(0, end - open - 1, statement.toTheEnd, false);
            out.append(text, done, open + 1).append(statement.out.end());
            done = end;
        }
        return out.append(text, done, text.length()).toString();
    }

    /** The statements after a mark, each one up to the first of its ends. */
    private String written(String[] marks) {
        String start = marks[0];
        DriverText.Seeker s = new DriverText.Seeker(text);
        for (int i = text.indexOf(start); i >= 0; ) {
            int at = i + start.length();
            // after a colon, only when it is a statement, or what SQLite did not understand
            if (marks.length > 1 || statements.isAt(at) || endsAt(i, "\": syntax error")) {
                int end = text.length();
                for (int m = 1; m < marks.length; m++) end = Math.min(end, s.seek(marks[m], at));
                at = hideIn(at, end, toTheEnd, false);
            }
            i = text.indexOf(start, at);
        }
        return out.end();
    }

    // ----- before a dash: insert into … values ('ana') - duplicate key … -----

    /** knex's, anywhere in the text: the statement goes up to the last dash before the stack. */
    private String beforeDash() {
        int length = text.length();
        Matcher frames = FRAME.matcher(text);
        Matcher nears = NEAR.matcher(text);
        Matcher words = FIRST_WORD.matcher(text);
        int near = StatementStart.find(nears, 0, length);
        int first = StatementStart.find(words, 0, length);
        for (int at = 0; at < length; ) {
            int end = StatementStart.find(frames, at, length);
            int next = end + 1;
            int dash = lastDash(at, end);
            if (dash < 0) {
                at = next;
                continue;
            }
            if (near < at) near = StatementStart.find(nears, at, length);
            // with the database's word that it is a statement, its first word is enough, or the wrong one
            boolean sure = near <= dash;
            int start = sure ? wrongWord(at, near, nears.group(1), dash) : dash;
            if (first < at) first = StatementStart.find(words, at, length);
            for (; first < start; first = StatementStart.find(words, first + 1, length)) {
                if (startsWord(first) && (sure || statements.isAt(first, dash))) start = first;
            }
            at = start == dash ? next : Math.max(next, hideIn(start, dash, from -> from <= dash ? dash : length, false));
        }
        return out.end();
    }

    private int lastDash(int from, int to) {
        for (int i = to - DASH.length(); i >= from; i--) if (text.startsWith(DASH, i)) return i;
        return -1;
    }

    /** Where the word the database did not understand is, the first time and whole, or {@code none}. */
    private int wrongWord(int from, int to, String wrong, int none) {
        if (wrong.isEmpty()) return none;
        for (int i = text.indexOf(wrong, from); i >= 0 && i + wrong.length() <= to; i = text.indexOf(wrong, i + 1)) {
            if (startsWord(i) && (i + wrong.length() == to || !isInValue(text.charAt(i + wrong.length())))) return i;
        }
        return none;
    }

    /** Is there no other word right before {@code at}? A {@code \n} written out ends with a letter. */
    private boolean startsWord(int at) {
        if (at == 0 || !isInValue(text.charAt(at - 1))) return true;
        return at > 1 && text.charAt(at - 2) == '\\' && "nrt".indexOf(text.charAt(at - 1)) >= 0;
    }

    // ----- between brackets -----

    /**
     * Spring and jOOQ ({@code SQL [select 'ana']; ERROR: …}, {@code bad SQL grammar [select 'ana']}) and Hibernate
     * ({@code could not execute query [ERROR: …] [select 'ana']}). Beyond the contract, Hibernate's HQL
     * ({@code Could not resolve attribute 'x' of 'Person' [from Person where name = 'ana']}), its statement when the first
     * word is wrong, and the one it writes before the error.
     */
    private String inBrackets() {
        DriverText.Seeker s = new DriverText.Seeker(text);
        // the statement is in the bracket after the one of the error
        boolean second = HIBERNATE.matcher(text).find();
        for (int open = text.indexOf('['); open >= 0; ) {
            int at = open + 1;
            boolean opens;
            if (endsAt(open, "executing SQL ")) {
                opens = isFirst(s, open);
                second = !opens;
            } else {
                opens = endsAt(open, "SQL grammar ") || endsAt(open, "SQL ") || (second && endsAt(open, "] "))
                        || (endsAt(open, " ") && (statements.isAt(at) || statements.isHql(at)));
            }
            if (opens) at = hideIn(at, text.length(), this::lastBracket, true);
            open = text.indexOf('[', at);
        }
        return out.end();
    }

    /**
     * Hibernate 7 writes the error in the first bracket and the statement in the second; Hibernate 6, with a native
     * query, the statement, the error and {@code [n/a]}.
     */
    private boolean isFirst(DriverText.Seeker s, int open) {
        if (statements.isAt(open + 1)) return true;
        int next = s.seek("] [", open);
        return s.seek("] [n/a]", open) < text.length() && !statements.isAt(next + 3);
    }

    private boolean endsAt(int end, String mark) {
        return text.startsWith(mark, end - mark.length());
    }

    // ----- the values -----

    /** Hides the values up to {@code to}, or to the bracket that closes, and says where it stopped. */
    private int hideIn(int from, int to, Unclosed unclosed, boolean bracket) {
        Matcher pieces = PIECE.matcher(text);
        int depth = 1;
        int at = from;
        while (at <= text.length() && pieces.find(at) && pieces.start() < to) {
            int open = pieces.start();
            at = pieces.end();
            char c = text.charAt(open);
            if (c == '[') depth++;
            else if (c == ']') {
                if (--depth == 0 && bracket) return at;
            } else if (c == '\'' || c == '"') at = quoted(open, unclosed);
            else if (c == '$' && at - open > 1 && text.charAt(at - 1) == '$') {
                int close = text.indexOf(text.substring(open, at), at);
                at = close < 0 ? unclosed.end(at) : close + at - open;
                out.hide(open, at);
            } else {
                // of a[1:3], the 3 is a number, and :3 is a placeholder
                boolean slice = c == ':' && open > from && isInValue(text.charAt(open - 1));
                int number = c == '#' || slice ? open + 1 : open;
                if (!slice && !isNumber(number)) continue;
                at = numberEnd(number);
                out.hide(number, at);
            }
        }
        return Math.max(to, out.done());
    }

    /** Hides the value of the quote at {@code open}, and says what comes after it. */
    private int quoted(int open, Unclosed unclosed) {
        int from = open + 1;
        char quote = text.charAt(open);
        int end = quote == '\'' ? singleEnd(from) : doubleEnd(from);
        if (end == text.length()) {
            // the quote that ends a text shown as code, with nothing after it
            if (onlySigns(from)) return end;
            end = unclosed.end(from);
        }
        boolean name = quote == '"' && end > from && end - from <= DriverText.SHORT && DriverText.isName(text, from, end);
        if (end > from && !name) out.hide(from, end);
        if (text.startsWith("\\\"", end)) end++;
        return end < text.length() && text.charAt(end) == quote ? end + 1 : end;
    }

    /** {@code ''} and {@code \'} are part of the value, and so is a quote before a letter ({@code 'O'Brien'}). */
    private int singleEnd(int from) {
        int at = from;
        while (at < text.length()) {
            char c = text.charAt(at);
            if (c == '\\' || (c == '\'' && text.startsWith("'", at + 1))) at += 2;
            else if (c != '\'' || (at + 1 < text.length() && isInValue(text.charAt(at + 1)))) at++;
            else return at;
        }
        return text.length();
    }

    /** In a text shown as code, both quotes have a backslash before. */
    private int doubleEnd(int from) {
        int end = text.indexOf(from > 1 && text.charAt(from - 2) == '\\' ? "\\\"" : "\"", from);
        return end < 0 ? text.length() : end;
    }

    /** For a quote that never closes: the statement goes up to the last bracket, and what the database said stays. */
    private int lastBracket(int from) {
        if (cut) return text.length(); // the bracket may be the value's
        int at = text.lastIndexOf("]; ");
        if (at < from) at = text.lastIndexOf(']');
        boolean hidden = text.startsWith(Redact.REDACTED, from) && at == from + Redact.REDACTED.length() - 1;
        return at < from || hidden ? text.length() : at;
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
        end++;
        while (end < text.length() && DriverText.isDigit(text.charAt(end))) end++;
        return end;
    }

    private static boolean isWord(char c) {
        return DriverText.isLetter(c) || DriverText.isDigit(c);
    }

    private static boolean isInValue(char c) {
        return isWord(c) || c >= '\u0080';
    }
}
