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
    // how far from the dash the database quotes the word that is wrong, and how long the word is
    private static final int MESSAGE = 250;
    private static final int WRONG = 100;
    // the spaces before the "at" of the stack
    private static final int INDENT = 20;

    private final String text;
    private final StatementStart start;
    private final StatementValues values;
    private final DriverText.Seeker s;

    private StatementText(String text) {
        this.text = text;
        start = new StatementStart(text);
        values = new StatementValues(text);
        s = new DriverText.Seeker(text);
    }

    static String clean(String text) {
        String clean = text;
        // in the text as it came: what is hidden adds no mark, and a list of values comes out several times longer
        for (String[] written : WRITTEN) if (text.contains(written[0])) clean = new StatementText(clean).written(written);
        if (text.contains(DASH)) clean = new StatementText(clean).beforeDash();
        return clean.indexOf('[') >= 0 ? new StatementText(clean).inBrackets() : clean;
    }

    /** After what SQLAlchemy, Drizzle, MyBatis and Ruby's sqlite3 write before it. */
    private String written(String[] written) {
        String mark = written[0];
        for (int i = text.indexOf(mark), at; i >= 0; i = text.indexOf(mark, at)) {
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
        for (int i = text.indexOf('['), at; i >= 0; i = text.indexOf('[', at)) {
            at = i + 1;
            // all of them end in a space, and what is already hidden is a bracket too
            if (i == 0 || text.charAt(i - 1) != ' ') continue;
            boolean opens = endsWith("SQL grammar ", i) || (endsWith("SQL ", i) && !endsWith("executing SQL ", i))
                    || (endsWith("] ", i) && start.is(at, text.length()));
            if (opens) at = values.hideUpToBracket(at);
        }
        return values.end();
    }

    /** Does what comes before {@code at} end with {@code mark}? */
    private boolean endsWith(String mark, int at) {
        return text.startsWith(mark, at - mark.length());
    }

    // ----- knex: insert into … values ('ana') - duplicate key … -----

    private int near = -1; // the dash of a database that did not understand the statement
    private int first = -1; // the first word of a statement

    /** Anywhere in the text, which is read up to each stack: what the driver said ends there. */
    private String beforeDash() {
        for (int at = 0; at < text.length(); ) {
            int end = stack(at);
            int dash = end - DASH.length();
            while (dash >= at && !(text.charAt(dash + 1) == '-' && text.startsWith(DASH, dash))) dash--;
            int next = end + 1;
            int from = dash < at ? dash : statement(at, dash);
            at = from == dash ? next : Math.max(next, hideUpTo(from, dash));
        }
        return values.end();
    }

    private int hideUpTo(int from, int dash) {
        return values.hide(from, dash, value -> value <= dash ? dash : text.length());
    }

    /** Where the statement before {@code dash} starts, from {@code from} on, or {@code dash} itself. */
    private int statement(int from, int dash) {
        if (near < from) near = nextNear(from);
        // with the database's word that it is a statement, its first word is enough, or the wrong one
        boolean sure = near <= dash;
        int at = sure ? wrongWord(from, dash) : dash;
        if (first < from) first = start.nextFirstWord(from);
        for (; first < at; first = start.nextFirstWord(first + 1)) if (sure || start.is(first, dash)) return first;
        return at;
    }

    /** The first line of the stack from {@code from} on, or the end of the text. */
    private int stack(int from) {
        for (int line = s.lineEnd(from); line < text.length(); line = s.lineEnd(line + 1)) {
            int indent = line + (text.charAt(line) == '\n' ? 1 : DriverText.WRITTEN_BREAK.length());
            int at = indent;
            while (at < text.length() && at < indent + INDENT && DriverText.isSpace(text.charAt(at))) at++;
            if (at > indent && text.startsWith("at ", at)) return line;
        }
        return text.length();
    }

    /** The next dash with {@code near "} after it, close and on the same line: {@code - near "selec": syntax error}. */
    private int nextNear(int from) {
        for (int dash = text.indexOf(DASH, from); dash >= 0; dash = text.indexOf(DASH, dash + 1)) {
            int quote = nearQuote(dash + 2);
            if (quote == text.length()) return quote;
            int mark = text.lastIndexOf(NEAR, quote);
            if (mark <= dash + MESSAGE && isPlain(dash, mark)) return dash;
        }
        return text.length();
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

    /** Where the word the database quoted is in the statement, whole, or {@code dash}. */
    private int wrongWord(int from, int dash) {
        int quote = nearQuote(near + 2);
        int end = quote + 1;
        while (end < text.length() && end <= quote + WRONG && DriverText.isLetter(text.charAt(end))) end++;
        String word = text.substring(quote + 1, end);
        if (word.isEmpty()) return dash;
        for (int at = text.indexOf(word, from); at >= 0 && at + word.length() <= near; at = text.indexOf(word, at + 1)) {
            if (start.startsWord(at) && StatementValues.closes(text, at + word.length() - 1)) return at;
        }
        return dash;
    }
}
