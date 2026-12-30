package sh.fita;

import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * The statement a library repeats in its error, or in a log beside it, with the values the app wrote in it by hand:
 * the statement stays, and its values do not ({@code contract/driver_text.json}, {@code statements}). What is a value is
 * in {@link StatementValues}.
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
    // beyond the contract, the code H2 writes after the statement: […]; SQL statement:\ninsert … [23505-232]
    static final Pattern CODE_OF_H2 = Pattern.compile(" \\[[0-9A-Z]{5}-[0-9]{3}\\]");
    // the first line of the stack, or another one: what the driver said ends before it
    private static final Pattern FRAME = Pattern.compile("(?:\\n|\\\\n)[" + StatementStart.SPACES + "]{1,20}at ");
    // what Go puts between the statement and the error: insert …: Error 1062 (23000): Duplicate entry …
    static final Pattern SAID = Pattern.compile(": (?=Error [0-9]{4}(?: \\([A-Za-z0-9_]{5}\\))?: |ERROR: |ERROR [0-9]{4} |pq: |SQLSTATE\\[|SQL logic error"
            + "|near \"|no such (?:table|column): |(?:UNIQUE|NOT NULL|CHECK|FOREIGN KEY) constraint failed)");
    // a database that did not understand the statement repeats it from the word that is wrong
    private static final Pattern NEAR = Pattern.compile("(?= - |: (?:Error [0-9]|ERROR|pq: |near ))[^\\n'\"]{1,250} near \\\\?['\"]([A-Za-z_]{0,100})");
    static final Pattern FIRST_WORD = Pattern.compile(
            "(?i:insert|replace|merge|update|delete|with|do|call|create|alter|select)(?=[" + StatementStart.SPACES + "]|\\\\[nrtNRT])");
    private static final String[] FIRST_WORDS = {"insert", "replace", "merge", "update", "delete", "with", "do", "call", "create", "alter", "select"};

    /** Is any of them in the text, before a space or one written out? Every text is asked, and a pattern would cost more. */
    static boolean hasFirstWord(String text) {
        for (int i = 2; i < text.length(); i++) {
            char c = text.charAt(i);
            if (c == '\\' ? i + 1 == text.length() || "nrtNRT".indexOf(text.charAt(i + 1)) < 0 : c != ' ' && !DriverText.isSpace(c)) continue;
            for (String word : FIRST_WORDS) {
                if (text.regionMatches(true, i - word.length(), word, 0, word.length())) return true;
            }
        }
        return false;
    }

    // the texts of Hibernate that have the error in a bracket, and the statement in the next one
    private static final Pattern HIBERNATE = Pattern.compile("executing SQL \\[|(?i:could not (?:prepare|execute|extract)) [A-Za-z ]{1,30}\\[");

    // Hibernate's Expecting a mutation query, but found `select …`, in 7 also between single quotes
    private static final String FOUND = " query, but found ";

    /**
     * What tells, of a text, whether a sentence of a driver starts from a place on and before another, where a statement
     * would start: it may be in the value the sentence repeats, which whoever fills in a form chooses, and the sentence is
     * read first. {@code null} when nobody asks.
     */
    interface Sentences {
        AfterSentence in(String text);
    }

    /** Does a sentence start from {@code from} on and before {@code to}? */
    interface AfterSentence {
        boolean test(int from, int to);
    }

    private final String text;
    private final boolean cut;
    private final AfterSentence sentence;
    private final StatementValues values;
    private final StatementStart statements;
    private final StatementValues.Unclosed toTheEnd;

    private StatementText(String text, boolean cut, boolean mysql, Sentences sentences) {
        this.text = text;
        sentence = sentences == null ? (from, to) -> false : sentences.in(text);
        this.cut = cut || text.endsWith("…");
        values = new StatementValues(text, mysql);
        statements = new StatementStart(text);
        toTheEnd = from -> text.length();
    }

    /** {@code mysql}: the text is about that database, or MariaDB, where double quotes have a value. */
    static String hide(String text, boolean cut, boolean mysql, Sentences sentences) {
        String out = text;
        for (String[] written : WRITTEN) {
            if (out.contains(written[0])) out = new StatementText(out, cut, mysql, sentences).written(written);
        }
        if (out.contains(DASH) || (out.contains(": ") && SAID.matcher(out).find())) out = new StatementText(out, cut, mysql, sentences).beforeError(false);
        return out.indexOf('[') >= 0 ? new StatementText(out, cut, mysql, sentences).inBrackets() : out;
    }

    /** Only the statements before a dash or a colon, each one up to the later of the last of both. */
    static String hideToLastError(String text, boolean cut, boolean mysql) {
        return new StatementText(text, cut, mysql, null).beforeError(true);
    }

    /**
     * Beyond the contract: the statement Hibernate found in place of another kind, up to the last quote before the
     * stack. The quote around it is not doubled inside, so the statement is read apart from the rest.
     */
    static String found(String text, boolean mysql) {
        if (!text.contains(FOUND)) return text;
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
            int length = end - open - 1;
            StatementValues statement = new StatementValues(text.substring(open + 1, end), mysql);
            statement.hide(0, length, from -> length);
            out.append(text, done, open + 1).append(statement.end());
            done = end;
        }
        return out.append(text, done, text.length()).toString();
    }

    /** The statements after a mark, each one up to the first of its ends. */
    private String written(String[] marks) {
        String start = marks[0];
        DriverText.Seeker s = new DriverText.Seeker(text);
        int last = 0;
        for (int i = text.indexOf(start); i >= 0; ) {
            if (sentence.test(last, i)) break;
            int at = i + start.length();
            // after a colon, only when it is a statement, or what SQLite did not understand
            if (marks.length > 1 || statements.isAt(at) || endsAt(i, "\": syntax error")) {
                int end = text.length();
                for (int m = 1; m < marks.length; m++) end = Math.min(end, s.seek(marks[m], at));
                if (isOfH2(text, at)) end = StatementStart.find(CODE_OF_H2.matcher(text), at, end);
                at = values.hide(at, end, toTheEnd);
            }
            last = at;
            i = text.indexOf(start, at);
        }
        return values.end();
    }

    /** Is the statement at {@code at} the one H2 repeats after its error? */
    static boolean isOfH2(String text, int at) {
        String mark = "; SQL statement:";
        return text.startsWith(mark + "\n", at - mark.length() - 1) || text.startsWith(mark + "\\n", at - mark.length() - 2);
    }

    // ----- before the error: insert into … values ('ana') - duplicate key … -----

    /**
     * knex's, anywhere in the text: the statement goes up to the last dash before the stack. And the same with a colon in
     * the place of the dash, when what comes after it is a database's error.
     */
    private String beforeError(boolean toLast) {
        int length = text.length();
        Matcher frames = FRAME.matcher(text);
        Matcher nears = NEAR.matcher(text);
        Matcher words = FIRST_WORD.matcher(text);
        Matcher sayings = SAID.matcher(text);
        int near = StatementStart.find(nears, 0, length);
        int said = StatementStart.find(sayings, 0, length);
        int first = StatementStart.find(words, 0, length);
        for (int at = 0; at < length; ) {
            int end = StatementStart.find(frames, at, length);
            int next = end + 1;
            int dash = lastDash(at, end);
            int colon = -1;
            for (; said < end; said = StatementStart.find(sayings, said + 1, length)) if (said >= at) colon = said;
            int last = Math.max(dash, colon);
            if (last < 0) {
                at = next;
                continue;
            }
            if (near < at) near = StatementStart.find(nears, at, length);
            // with the database's word that it is a statement, its first word is enough, or the wrong one
            boolean sure = near <= last && text.startsWith(DASH, near);
            int start = near <= last ? wrongWord(at, near, nears.group(1), last) : last;
            if (first < at) first = StatementStart.find(words, at, length);
            for (; first < start; first = StatementStart.find(words, first + 1, length)) {
                if (startsWord(first) && (sure || statements.isAt(first, last))) start = first;
            }
            int stop = toLast || colon <= start ? last : colon;
            if (start < stop && sentence.test(at, start)) break;
            at = start >= stop ? next : Math.max(next, values.hide(start, stop, from -> from <= stop ? stop : length));
        }
        return values.end();
    }

    private int lastDash(int from, int to) {
        for (int i = to - DASH.length(); i >= from; i--) if (text.startsWith(DASH, i)) return i;
        return -1;
    }

    /** Where the word the database did not understand is, the first time and whole, or {@code none}. */
    private int wrongWord(int from, int to, String wrong, int none) {
        if (wrong.isEmpty()) return none;
        for (int i = text.indexOf(wrong, from); i >= 0 && i + wrong.length() <= to; i = text.indexOf(wrong, i + 1)) {
            if (startsWord(i) && (i + wrong.length() == to || !StatementValues.isInValue(text.charAt(i + wrong.length())))) return i;
        }
        return none;
    }

    /** Is there no other word right before {@code at}? A {@code \n} written out ends with a letter. */
    private boolean startsWord(int at) {
        if (at == 0 || !StatementValues.isInValue(text.charAt(at - 1))) return true;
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
        Matcher hibernate = HIBERNATE.matcher(text);
        int said = StatementStart.find(hibernate, 0, text.length());
        boolean second = said < text.length();
        int last = 0;
        for (int open = text.indexOf('['); open >= 0; ) {
            int at = open + 1;
            boolean opens;
            if (endsAt(open, "executing SQL ")) {
                opens = isFirst(s, open);
                second = !opens;
            } else {
                boolean isSecond = second && open > said && endsAt(open, "] ");
                if (isSecond) {
                    said = StatementStart.find(hibernate, open, text.length());
                    second = said < text.length();
                }
                opens = endsAt(open, "SQL grammar ") || endsAt(open, "SQL ") || isSecond
                        || (endsAt(open, " ") && (statements.isAt(at) || statements.isHql(at)));
            }
            if (opens) {
                if (sentence.test(last, open)) break;
                at = values.hideInBracket(at, this::lastBracket);
                last = at;
            }
            open = text.indexOf('[', at);
        }
        return values.end();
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

    /** For a quote that never closes: the statement goes up to the last bracket, and what the database said stays. */
    private int lastBracket(int from) {
        if (cut) return text.length(); // the bracket may be the value's
        int at = text.lastIndexOf("]; ");
        if (at < from) at = text.lastIndexOf(']');
        boolean hidden = text.startsWith(Redact.REDACTED, from) && at == from + Redact.REDACTED.length() - 1;
        return at < from || hidden ? text.length() : at;
    }
}
