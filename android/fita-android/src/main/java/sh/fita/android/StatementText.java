package sh.fita.android;

/**
 * The statements that a library repeats in its error, with the values the app wrote in them by hand ({@code [SQL: select
 * 'ana']}, {@code insert into … values ('ana') - duplicate key …}, {@code SQL [select 'ana']; ERROR: …}). The statement
 * stays, and its values leave ({@link StatementValues}). The rule is in {@code contract/driver_text.json}, under {@code
 * statements_about}.
 *
 * <p>Each search goes over the text once, forward: a statement that begins thousands of times does not read it again.
 */
final class StatementText {
    /** What comes before a statement, and what may come after it. */
    private static final String[][] WRITTEN = {
        {"[SQL: ", "]\n", "]" + DriverText.WRITTEN_BREAK},
        {"Failed query: ", "\nparams: ", DriverText.WRITTEN_BREAK + "params: "},
        {"### SQL: ", "\n###", DriverText.WRITTEN_BREAK + "###"},
        {":\n"},
        {":" + DriverText.WRITTEN_BREAK},
    };
    private static final String DASH = " - ";
    private static final String NEAR = " near ";
    // what a database says after a colon, besides its number
    private static final String[] SAID = {
        "ERROR: ", "pq: ", "SQLSTATE[", "SQL logic error", "near \"", "no such table: ", "no such column: ",
        "UNIQUE constraint failed", "NOT NULL constraint failed", "CHECK constraint failed", "FOREIGN KEY constraint failed",
    };
    private static final String[] NEAR_AFTER = {" ERROR", " pq: ", " near "};
    // how far from the dash the database quotes the word that is wrong, and how long the word is
    private static final int MESSAGE = 250;
    private static final int WRONG = 100;
    // the spaces before the "at" of the stack
    private static final int INDENT = 20;

    private final String text;
    private final StatementStart start;
    private final StatementValues values;
    private final DriverText.Seeker s;

    private final FirstSentence.In sentences;
    private final boolean toLast;

    private StatementText(String text, boolean mysql, FirstSentence order) {
        this(text, mysql, order, false);
    }

    private StatementText(String text, boolean mysql, FirstSentence order, boolean toLast) {
        this.text = text;
        start = new StatementStart(text);
        values = new StatementValues(text, mysql);
        s = new DriverText.Seeker(text);
        sentences = order == null ? null : order.new In(text);
        this.toLast = toLast;
    }

    /** With an {@code order}, each search stops at the first statement that comes after a sentence, which is read before it. */
    static String clean(String text, boolean mysql, FirstSentence order) {
        String clean = text;
        // in the text as it came: what is hidden adds no mark, and a list of values comes out several times longer
        for (String[] written : WRITTEN) if (text.contains(written[0])) clean = new StatementText(clean, mysql, order).written(written);
        if (text.contains(DASH) || nextSaid(text, 0) < text.length()) clean = new StatementText(clean, mysql, order).beforeError();
        return clean.indexOf('[') >= 0 ? new StatementText(clean, mysql, order).inBrackets() : clean;
    }

    /** Only the ones before a dash or a colon, each up to the later of the two: what looks like the other may be in a value. */
    static String cleanToLast(String text, boolean mysql) {
        return new StatementText(text, mysql, null, true).beforeError();
    }

    private boolean isAfterSentence(int from, int to) {
        return sentences != null && sentences.isBetween(from, to);
    }

    /** After what SQLAlchemy, Drizzle, MyBatis and Ruby's sqlite3 write before it. */
    private String written(String[] written) {
        String mark = written[0];
        for (int i = text.indexOf(mark), at = 0; i >= 0; i = text.indexOf(mark, at)) {
            if (isAfterSentence(at, i)) break;
            at = i + mark.length();
            // after a colon, only when it is a statement, or what SQLite did not understand
            if (written.length == 1 && !start.is(at, text.length()) && !endsWith("\": syntax error", i)) continue;
            int end = text.length();
            for (int k = 1; k < written.length; k++) end = Math.min(end, s.seek(written[k], at));
            at = values.hide(at, end, from -> text.length());
        }
        return values.end();
    }

    /** Spring's {@code SQL […]} and {@code bad SQL grammar […]}, and Hibernate's {@code [ERROR: …] [select …]}. */
    private String inBrackets() {
        int last = 0;
        for (int i = text.indexOf('['), at; i >= 0; i = text.indexOf('[', at)) {
            at = i + 1;
            // all of them end in a space, and what is already hidden is a bracket too
            if (i == 0 || text.charAt(i - 1) != ' ') continue;
            boolean opens = endsWith("SQL grammar ", i) || (endsWith("SQL ", i) && !endsWith("executing SQL ", i))
                    || (endsWith("] ", i) && start.is(at, text.length()));
            if (!opens) continue;
            if (isAfterSentence(last, i)) break;
            at = last = values.hideUpToBracket(at);
        }
        return values.end();
    }

    /** Does what comes before {@code at} end with {@code mark}? */
    private boolean endsWith(String mark, int at) {
        return text.startsWith(mark, at - mark.length());
    }

    // ----- knex: insert into … values ('ana') - duplicate key … And Go, with a colon: …: Error 1062 (23000): … -----

    private int near = -1; // the dash or the colon of a database that did not understand the statement
    private int first = -1; // the first word of a statement
    private int said = -1; // the colon before what a database says

    /** Anywhere in the text, which is read up to each stack: what the driver said ends there. */
    private String beforeError() {
        for (int at = 0; at < text.length(); ) {
            int end = stack(s, at, false);
            int dash = end - DASH.length();
            while (dash >= at && !(text.charAt(dash + 1) == '-' && text.startsWith(DASH, dash))) dash--;
            int colon = -1;
            if (said < at) said = nextSaid(text, at);
            for (; said < end; said = nextSaid(text, said + 1)) colon = said;
            int last = Math.max(dash, colon);
            int from = last < at ? last : statement(at, last);
            int stop = toLast || colon <= from ? last : colon;
            if (last >= at && from < stop && isAfterSentence(at, from)) break;
            at = Math.max(end + 1, last < at || from >= stop ? 0 : hideUpTo(from, stop));
        }
        return values.end();
    }

    private int hideUpTo(int from, int stop) {
        return values.hide(from, stop, value -> value <= stop ? stop : text.length());
    }

    /** Where the statement before {@code last} starts, from {@code from} on, or {@code last} itself. */
    private int statement(int from, int last) {
        if (near < from) near = nextNear(from);
        // with the database's word that it is a statement, its first word is enough, or the wrong one
        int at = near <= last ? wrongWord(from, last) : last;
        boolean sure = near <= last && text.startsWith(DASH, near);
        if (first < from) first = start.nextFirstWord(from);
        for (; first < at; first = start.nextFirstWord(first + 1)) {
            if (start.startsWord(first) && (sure || start.is(first, last))) return first;
        }
        return at;
    }

    /**
     * The first line of the stack from {@code from} on, or the end of the text. The {@code caller} is what an ORM
     * writes below its query: {@code ↳ app/models/user.rb:12}.
     */
    static int stack(DriverText.Seeker s, int from, boolean caller) {
        String text = s.text;
        for (int line = s.lineEnd(from); line < text.length(); line = s.lineEnd(line + 1)) {
            int indent = line + (text.charAt(line) == '\n' ? 1 : DriverText.WRITTEN_BREAK.length());
            int at = indent;
            while (at < text.length() && at < indent + INDENT && DriverText.isSpace(text.charAt(at))) at++;
            if ((at > indent && text.startsWith("at ", at)) || (caller && text.startsWith("↳", at))) return line;
        }
        return text.length();
    }

    /** The next colon with what a database says after it, or the end of the text. */
    static int nextSaid(String text, int from) {
        for (int at = text.indexOf(": ", from); at >= 0; at = text.indexOf(": ", at + 1)) {
            for (String said : SAID) if (text.startsWith(said, at + 2)) return at;
            if (isNumbered(text, at + 2)) return at;
        }
        return text.length();
    }

    /** {@code Error 1062: }, {@code Error 1062 (23000): } and {@code ERROR 1062 }. */
    private static boolean isNumbered(String text, int at) {
        boolean go = text.startsWith("Error ", at);
        if (!go && !text.startsWith("ERROR ", at)) return false;
        int end = at + 6;
        while (end < text.length() && end < at + 10 && DriverText.isDigit(text.charAt(end))) end++;
        if (end < at + 10) return false;
        if (!go) return text.startsWith(" ", end);
        if (text.startsWith(": ", end)) return true;
        if (!text.startsWith(" (", end) || !text.startsWith("): ", end + 7)) return false;
        for (int i = end + 2; i < end + 7; i++) if (!StatementWords.isWordChar(text.charAt(i))) return false;
        return true;
    }

    /** The next dash or colon with {@code near "} after it, close and on the same line: {@code - near "selec": syntax error}. */
    private int nextNear(int from) {
        for (int at = from; at < text.length(); at++) {
            char c = text.charAt(at);
            if ((c != ' ' || !text.startsWith(DASH, at)) && (c != ':' || !isBeforeNear(at))) continue;
            int quote = nearQuote(at + 1);
            if (quote == text.length()) return quote;
            int mark = text.lastIndexOf(NEAR, quote);
            if (mark <= at + MESSAGE && isPlain(at, mark)) return at;
        }
        return text.length();
    }

    private boolean isBeforeNear(int colon) {
        for (String word : NEAR_AFTER) if (text.startsWith(word, colon + 1)) return true;
        return text.startsWith(" Error ", colon + 1) && colon + 8 < text.length() && DriverText.isDigit(text.charAt(colon + 8));
    }

    /** The quote after the next {@code near}, or the end of the text. */
    private int nearQuote(int from) {
        for (int mark = s.seek(NEAR, from); mark < text.length(); mark = s.seek(NEAR, mark + 1)) {
            int quote = mark + NEAR.length();
            if (text.startsWith("\\", quote)) quote++;
            if (text.startsWith("\"", quote) || text.startsWith("'", quote)) return quote;
        }
        return text.length();
    }

    private boolean isPlain(int from, int to) {
        for (int at = from; at < to; at++) if ("\n'\"".indexOf(text.charAt(at)) >= 0) return false;
        return true;
    }

    /** Where the word the database quoted is in the statement, whole, or {@code last}. */
    private int wrongWord(int from, int last) {
        int quote = nearQuote(near + 1);
        int end = quote + 1;
        while (end < text.length() && end <= quote + WRONG && DriverText.isLetter(text.charAt(end))) end++;
        String word = text.substring(quote + 1, end);
        if (word.isEmpty()) return last;
        for (int at = text.indexOf(word, from); at >= 0 && at + word.length() <= near; at = text.indexOf(word, at + 1)) {
            if (start.startsWord(at) && StatementValues.closes(text, at + word.length() - 1)) return at;
        }
        return last;
    }
}
