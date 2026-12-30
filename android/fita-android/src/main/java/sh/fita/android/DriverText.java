package sh.fita.android;

import java.util.Arrays;
import java.util.LinkedHashSet;
import java.util.Set;

/**
 * What a database driver writes in a text, and that never leaves the app ({@code contract/driver_text.json}): the
 * password in a connection address ({@link AddressText}), the values of the row in the message of an error
 * ({@code Key (email)=(ana@example.com) already exists.}) and the ones in the statement that a library repeats beside
 * it ({@link StatementText}) or that an ORM logs ({@link QueryLog}). An app gets that text from its own server and repeats it in
 * its errors and logs, and so it is looked for in every text, and no option lets it through.
 *
 * <p>Beyond the contract, the SQL in the message of the device's own database leaves whole ({@link SqlText}),
 * and so do the values in the queries it writes in Logcat ({@link SqliteLog}).
 *
 * <p>What says where it broke stays: the constraint, the table and the columns. It only goes forward over a text that
 * comes from outside, with no regular expression.
 */
final class DriverText {
    private DriverText() {}

    /** The text without the passwords and the values. */
    static String clean(String text) {
        return clean(text, Known.NOTHING);
    }

    static String clean(String text, Known known) {
        String out = text.contains("://") ? AddressText.hidePasswords(text) : text;
        if (!known.query) return hideKnown(out, known);
        // a text that is only a row goes first: a value in it could be taken for the start of a query
        String row = QueryLog.hideRow(out);
        return row != null ? row : QueryLog.hideOpening(hideKnown(out, known));
    }

    /**
     * What comes first is what the text is, and the rules read it in that order. But where a statement ends is not
     * always certain: a value may have a quote nobody escaped, or a database's error in it, and a text may be many logs,
     * one after the other. So each rule also reads, alone, the text as it came, and what any of them hides is hidden.
     */
    private static String hideKnown(String text, Known known) {
        String inOrder = hideInOrder(text, known);
        boolean changed = !inOrder.equals(text);
        // most texts have neither a value nor a statement, and are read once
        if (!changed && new StatementWords(text).nextFirstWord(0) == text.length()) return text;
        Readings all = read(text, inOrder, known, changed);
        if (!all.areFound()) {
            // the log of a query goes out without its colours. One inside another leaves a new one, and only once are they
            // taken out: one by one could take forever
            String plain = QueryLog.withoutColors(text);
            if (plain.equals(text) || !QueryLog.withoutColors(plain).equals(plain)) return Redact.REDACTED;
            all = read(plain, hideInOrder(plain, known), known, changed);
        }
        return all.areFound() ? all.end() : Redact.REDACTED;
    }

    private static Readings read(String text, String inOrder, Known known, boolean changed) {
        Known all = withDatabase(text, known);
        Readings out = new Readings(text);
        out.add(text, inOrder);
        addStatements(out, text, all, changed);
        String sentences = hideSentences(text, 0);
        out.add(text, sentences);
        out.add(text, QueryLog.hideLeads(text, all));
        addPlainer(out, text, known);
        // a value in a sentence may have "params: [" in it, which takes what is after it, a query with values too
        String told = Readings.blankHidden(text, sentences);
        if (!told.equals(text)) out.add(told, hideInOrder(told, known));
        // in standard SQL a backslash escapes nothing: the quote after it closes the value
        String standard = text.replace("\\'", "x'");
        if (!standard.equals(text)) {
            out.add(standard, hideInOrder(standard, known));
            addStatements(out, standard, all, changed);
            addPlainer(out, standard, known);
        }
        return out;
    }

    private static void addStatements(Readings out, String text, Known known, boolean changed) {
        out.add(text, StatementText.clean(text, known.mysql, null));
        out.add(text, StatementText.cleanToLast(text, known.mysql));
        out.add(text, QueryLog.hideEach(text, known, changed));
    }

    /** As though the statements with more words before the table were not any: what follows them may be read otherwise. */
    private static void addPlainer(Readings out, String text, Known known) {
        String plainer = ExtraWords.blank(text);
        if (!plainer.equals(text)) out.add(plainer, hideInOrder(plainer, known));
    }

    private static Known withDatabase(String text, Known known) {
        return known.mysql || Mysql.is(text) ? known.withMysql() : known;
    }

    private static String hideInOrder(String text, Known known) {
        // knowing the logger never hides less: its rules read what is left of the text after all the others
        return known.query ? hideOnce(hideOnce(text, known.withoutQuery()), known) : hideOnce(text, known);
    }

    private static String hideOnce(String text, Known known) {
        Known all = withDatabase(text, known);
        String out = SqlText.clean(text);
        out = SqliteLog.hide(out, all.mysql);
        // a query in the value of a sentence is not one, nor is a sentence in the value of a query
        FirstSentence order = new FirstSentence();
        out = hideQueries(out, all, order);
        if (order.rest() > 0) out = hideQueries(hideSentences(out, order.rest()), all, null);
        out = hideSentences(out, 0);
        return text.indexOf('\n') >= 0 || text.contains(WRITTEN_BREAK) ? ServerLines.hide(out) : out;
    }

    private static String hideQueries(String text, Known known, FirstSentence order) {
        // before anything reads the statement in it as one of a sentence
        String out = QueryObject.hide(text, known.mysql, order);
        out = StatementText.clean(out, known.mysql, order);
        return QueryLog.hide(out, known, order);
    }

    /** Only the ones that start before the last {@code rest} characters. */
    private static String hideSentences(String text, int rest) {
        String out = NotAddress.hide(ObjectText.hideConsidered(text, rest), rest);
        // each sentence is only looked for in a text with its sign, which most do not have
        StringBuilder signs = new StringBuilder();
        for (char sign : SIGNS) if (out.indexOf(sign) >= 0) signs.append(sign);
        String present = signs.toString();
        for (Sentence s : SENTENCES) {
            if (present.indexOf(s.sign) >= 0 && out.contains(s.start)) out = hideSentence(out, s, out.length() - rest);
        }
        return out;
    }

    /** A line break as a {@code repr} writes it. */
    static final String WRITTEN_BREAK = "\\n";

    /** A text being copied, with the pieces to hide, in order, replaced. */
    static final class Copy {
        private final String text;
        private StringBuilder out;
        private int done;

        Copy(String text) {
            this.text = text;
        }

        /** What was already hidden never comes back: a piece that starts in it only makes it longer. */
        void hide(int from, int to) {
            put(from, to, Redact.REDACTED);
        }

        /** The same, with something else in the place of the piece. */
        void put(int from, int to, String mark) {
            if (from < done) {
                done = Math.max(done, to);
                return;
            }
            if (out == null) out = new StringBuilder(text.length());
            if (from == done + 1) out.append(text.charAt(done)); // the comma of a list of values
            else out.append(text, done, from);
            out.append(mark);
            done = to;
        }

        /** Where the last piece hidden ends. */
        int done() {
            return done;
        }

        String end() {
            return out == null ? text : out.append(text, done, text.length()).toString();
        }
    }

    /**
     * The search of one text, which only goes forward: a mark already found further on, or that is in no other place,
     * is not looked for again. Without this, a text with the same beginning thousands of times would be read to the
     * end each time. The marks of a search are few, and a short list is cheaper than a map on a phone.
     */
    static final class Seeker {
        final String text;
        private final String[] marks = new String[8];
        private final int[] places = new int[marks.length];
        private int read; // up to where columns() went
        private int columns = -1;
        private int named; // up to where nameEnd() went
        private int closing = -1;
        private int last;
        private int lastTo = -1;

        Seeker(String text) {
            this.text = text;
        }

        /** Where {@code mark} is from {@code from} on, or the end of the text. */
        int seek(String mark, int from) {
            int i = 0;
            while (marks[i] != null && !marks[i].equals(mark)) i++;
            if (marks[i] != null && places[i] >= from) return places[i];
            int at = text.indexOf(mark, from);
            marks[i] = mark;
            places[i] = at < 0 ? text.length() : at;
            return places[i];
        }

        /** Where the line of {@code from} ends: at a line break, real or written. */
        int lineEnd(int from) {
            return Math.min(seek("\n", from), seek(WRITTEN_BREAK, from));
        }

        /** The last {@code mark} of the line of {@code from}, or the end of the text: a value may have a line break. */
        int lastOfLine(String mark, int from) {
            for (int at = lineEnd(from) - 1; at >= from; at--) if (text.startsWith(mark, at)) return at;
            return text.length();
        }

        /** The same, where the value is written with its line breaks as {@code \n}, and only a real one ends the line. */
        int lastOfRealLine(String mark, int from) {
            for (int at = seek("\n", from) - 1; at >= from; at--) if (text.startsWith(mark, at)) return at;
            return text.length();
        }

        /** Where the name with spaces that is at {@code from} ends, if there is one: at {@code from} itself, without it. */
        int nameEnd(int from) {
            if (named < from) named = from;
            while (named < text.length() && isNameChar(text.charAt(named))) named++;
            return named;
        }

        /** The quote that closes the piece of a statement from {@code from} on, or the end of the text: the value may have quotes of its own. */
        int closingQuote(int from) {
            if (closing < from) closing = text.indexOf('"', from);
            while (closing >= 0 && closing + 1 < text.length() && !isAfterQuote(text.charAt(closing + 1))) closing = text.indexOf('"', closing + 1);
            if (closing < 0) closing = text.length();
            return closing;
        }

        /** The last {@code mark} before {@code to}, or -1. */
        int lastBefore(char mark, int to) {
            if (lastTo != to) last = text.lastIndexOf(mark, to);
            lastTo = to;
            return last;
        }

        /** The last {@code " ("} that ends before {@code to}, on the same line, or -1. */
        int columns(int to) {
            for (; read < to - 1; read++) {
                if (text.charAt(read) == '\n') columns = -1;
                else if (text.charAt(read) == ' ' && text.charAt(read + 1) == '(') columns = read;
            }
            return to < 1 || text.charAt(to - 1) == '\n' ? -1 : columns;
        }
    }

    // ----- the sentences of the databases -----

    /** A place in the text, found from {@code from} on, or -1. */
    private interface Place {
        int find(Seeker s, int from);
    }

    /** A character the sentence has, what comes before the value, and where the value starts and ends. */
    private static final class Sentence {
        final char sign;
        final String start;
        final Place value;
        final Place end;

        /** The value comes right after {@code start}. */
        Sentence(char sign, String start, Place end) {
            this(sign, start, (s, from) -> from, end);
        }

        Sentence(char sign, String start, Place value, Place end) {
            this.sign = sign;
            this.start = start;
            this.value = value;
            this.end = end;
        }
    }

    /** The value goes up to the first of {@code marks}. Without one, it is not a value. */
    private static Place upTo(String... marks) {
        return (s, from) -> {
            int end = s.text.length();
            for (String mark : marks) end = Math.min(end, s.seek(mark, from));
            return end < s.text.length() ? end : -1;
        };
    }

    /** The value goes up to the last {@code mark} of the line. */
    private static Place toLast(String mark) {
        return (s, from) -> s.lastOfLine(mark, from);
    }

    /** The value goes up to {@code end}, unless what is there is not one. */
    private static Place unless(Kept kept, Place end) {
        return (s, from) -> {
            int to = end.find(s, from);
            return to > from && to - from <= SHORT && kept.is(s.text, from, to) ? -1 : to;
        };
    }

    private interface Kept {
        boolean is(String text, int from, int to);
    }

    /** The value is after a quote, which a {@code repr} may have escaped. */
    private static Place quoted(char quote) {
        return (s, from) -> {
            int at = from;
            while (at < s.text.length() && s.text.charAt(at) == '\\') at++;
            return at < s.text.length() && s.text.charAt(at) == quote ? at + 1 : -1;
        };
    }

    /** The value is after a type and {@code then}, near: {@code for type integer: }. */
    private static Place after(String then) {
        return after(then, SHORT);
    }

    private static Place after(String then, int within) {
        return (s, from) -> {
            int at = s.seek(then, from) + then.length();
            return at - from > within ? -1 : at;
        };
    }

    /** {@code column "…" does not exist}: a name stays, and the value of who mixed up the quotes does not. */
    private static Sentence missing(String what) {
        return new Sentence('"', what + " ", QUOTE, unless(DriverText::isName, upTo("\" does not exist", "\\\" does not exist")));
    }

    /** What Postgres says of a JSON. */
    private static Sentence expected(String what) {
        return toLastQuote("Expected " + what + ", but found ", '"');
    }

    /** The value goes from the quote after {@code start} to the last one of the line. */
    private static Sentence toLastQuote(String start, char quote) {
        return new Sentence(quote, start, quoted(quote), toLast(String.valueOf(quote)));
    }

    /** The same, and then the quote. */
    private static Place typed(String then, char quote) {
        Place type = after(then);
        Place opening = quoted(quote);
        return (s, from) -> {
            int at = type.find(s, from);
            return at < 0 ? -1 : opening.find(s, at);
        };
    }

    private static final Place KEY_END = upTo(") already exists", ") is not present in", ") is still referenced", ") conflicts with");
    // how far the columns of a key go: Key (email)=(
    private static final int COLUMNS = 1000;
    // how long the name of a type, a word or the name of a column is, at most
    static final int SHORT = 300;
    // how far the object of a call is, after the lines of the app's code that Prisma writes
    private static final int CODE = 2000;
    private static final Place QUOTE = quoted('"');
    private static final Place APOSTROPHE = quoted('\'');

    private static final String BINARY = " into binary format for ";
    private static final String TEXT = " into text format for ";
    private static final String COMMAND = "], CommandType='";

    // in the order of the contract
    private static final Sentence[] SENTENCES = {
        // Postgres, in any language of the server
        new Sentence('(', ")=(", DriverText::keyEnd),
        new Sentence('(', "Failing row contains (", DriverText::rowEnd),
        new Sentence('"', "invalid input syntax for ", typed(": ", '"'), toLast("\"")),
        new Sentence('"', "invalid input value for ", typed(": ", '"'), toLast("\"")),
        new Sentence('"', "malformed array literal: ", QUOTE, toLast("\"")),
        new Sentence('"', "malformed record literal: ", QUOTE, toLast("\"")),
        new Sentence('"', "field value out of range: ", QUOTE, toLast("\"")),
        new Sentence('"', "value ", QUOTE, upTo("\" is out of range", "\\\" is out of range")),
        new Sentence('"', " at or near ", QUOTE, unless(DriverText::isWord, (s, from) -> s.closingQuote(from + 1))),
        missing("column"),
        // SQLite
        new Sentence('"', "near ", QUOTE, unless(DriverText::isWord, upTo("\": syntax error", "\\\": syntax error"))),
        new Sentence('"', "unrecognized token: ", QUOTE, toLast("\"")),
        // MySQL and MariaDB
        new Sentence('\'', "Duplicate entry ", APOSTROPHE, DriverText::entryEnd),
        new Sentence('\'', "Truncated incorrect ", typed(" value: ", '\''), toLast("'")),
        new Sentence('\'', " value: ", APOSTROPHE, upTo("' for column", "' for function")),
        new Sentence('\'', " near ", APOSTROPHE, upTo("' at line ")),
        // SQL Server
        new Sentence('(', "The duplicate key value is (", (s, from) -> s.seek(").", from)),
        new Sentence('\'', "varchar value ", APOSTROPHE, upTo("' to data type")),
        new Sentence('\'', "Truncated value: ", APOSTROPHE, toLast("'")),
        // Oracle
        new Sentence('(', "row with column values (", toLast(")")),
        // MongoDB
        new Sentence('{', "dup key: {", toLast("}")),
        // what a library adds: the parameters of the statement
        new Sentence(':', "\nparams: ", (s, from) -> s.text.length()),
        new Sentence(':', WRITTEN_BREAK + "params: ", (s, from) -> s.text.length()),
        new Sentence('[', "[parameters: ", (s, from) -> s.lastOfRealLine("]", from)),
        // Go, about an address it could not read
        new Sentence('"', "invalid port ", QUOTE, upTo("\" after host", "\\\" after host")),
        new Sentence('"', "invalid URL escape ", QUOTE, toLast("\"")),
        // Postgres, a value that does not fit its format
        new Sentence('"', "invalid value ", QUOTE, upTo("\" for \"", "\\\" for \\\"")),
        // Java's Postgres driver: a value of the wrong type, and the statement with a quote that never closes
        new Sentence(':', "Bad value for type ", after(" : "), Seeker::lineEnd),
        new Sentence(':', "Bad value for type timestamp/date/time: ", Seeker::lineEnd),
        new Sentence('S', " started at position ", after(" in SQL "), (s, from) -> s.seek(". Expected ", from)),
        // Laravel writes the values in the statement with no quotes: the whole of it goes
        new Sentence('(', " (Connection: ", after(", SQL: "), toLastOfText(')')),
        new Sentence('(', " (SQL: ", toLastOfText(')')),
        // more of Postgres
        missing("role"),
        missing("database"),
        missing("relation"),
        new Sentence('"', "invalid value for parameter ", typed(": ", '"'), toLast("\"")),
        toLastQuote(" in tsquery: ", '"'),
        new Sentence('"', "time zone ", QUOTE, upTo("\" not recognized", "\\\" not recognized")),
        // more of SQLite
        new Sentence('"', "no such column: ", QUOTE, unless(DriverText::isName, upTo("\" - should this be", "\\\" - should this be"))),
        new Sentence(':', "no such column: ", DriverText::unlessNamed),
        toLastQuote("bad JSON path: ", '\''),
        // more of MySQL
        toLastQuote("XPATH syntax error: ", '\''),
        toLastQuote(" can't be set to the value of ", '\''),
        new Sentence('\'', "Unknown column ", APOSTROPHE, unless(DriverText::isName, upTo("' in '"))),
        new Sentence('\'', "Unknown database ", APOSTROPHE, unless(DriverText::isName, toLast("'"))),
        // more of MongoDB
        new Sentence('\'', "Failed to parse ", typed(" ", '\''), upTo("' in $convert")),
        new Sentence('\'', "Error parsing date string ", APOSTROPHE, upTo("'; ")),
        toLastQuote("unrecognized time zone identifier: ", '"'),
        new Sentence('{', " with non-numeric argument: {", toLast("}")),
        new Sentence('{', " of non-numeric type. {", upTo("} has the field ")),
        new Sentence('{', "Cannot create field ", after(" in element {"), toLast("}")),
        new Sentence(':', "unknown operator: ", DriverText::unlessNamed),
        new Sentence('$', "Unknown expression ", DriverText::unlessNamed),
        toLastQuote("no such command: ", '\''),
        // Redis, and its client for Python
        new Sentence('\'', "unknown command ", APOSTROPHE, upTo("', with args beginning")),
        new Sentence('`', "unknown command ", quoted('`'), upTo("`, with args beginning")),
        toLastQuote("with args beginning with: ", '\''),
        toLastQuote("with args beginning with: ", '`'),
        new Sentence('\'', "unknown subcommand ", APOSTROPHE, upTo("'. Try ")),
        toLastQuote(" for CONFIG SET - ", '\''),
        new Sentence('\'', "Error in ACL SETUSER modifier ", APOSTROPHE, upTo("': ")),
        new Sentence('\'', "user_script:", typed(" near ", '\''), toLast("'")),
        new Sentence('(', "Command # ", after(" ("), upTo(") of pipeline caused error")),
        // a number that does not fit, with the expression around it, in MySQL
        toLastQuote(" value is out of range in ", '\''),
        // what Postgres says of a JSON, without the label of its line
        new Sentence('"', "Token ", QUOTE, upTo("\" is invalid", "\\\" is invalid")),
        expected("end of input"),
        expected("array element or \"]\""),
        expected("\",\" or \"]\""),
        expected("\":\""),
        expected("JSON value"),
        expected("string"),
        expected("string or \"}\""),
        expected("\",\" or \"}\""),
        new Sentence(':', "JSON data, line ", after(": "), Seeker::lineEnd),
        // asyncpg, which cuts the value: $1: 'ana' ('str' object cannot be interpreted as an integer)
        new Sentence('(', "invalid input for query argument $", after(": "), DriverText::reason),
        // pgx, which writes any value of Go there
        new Sentence('(', "unable to encode ", DriverText::formatEnd),
        toLastQuote("invalid UUID ", '\''),
        toLastQuote("invalid UUID ", '"'),
        new Sentence('"', "near ", QUOTE, DriverText::pieceEnd),
        // MongoDB, the query it could not run
        new Sentence(':', "error processing query: ", after("Tree: ", CODE), DriverText::queryEnd),
        // Hibernate's parameters, and what it read
        new Sentence('[', "binding parameter ", after("- ["), toLastOfText(']')),
        new Sentence('[', "extracted value ", after("-> ["), toLastOfText(']')),
        new Sentence('[', "extracted value ", after("- ["), toLastOfText(']')),
        // EF Core's
        new Sentence('[', "[Parameters=[", DriverText::commandEnd),
        // TypeORM's and Drizzle's, when the query is in a text of its own
        new Sentence('[', "-- PARAMETERS: [", toLast("]")),
        new Sentence('[', "-- params: [", toLast("]")),
        // knex's
        new Sentence('[', "bindings: [", DriverText::knexEnd),
        new Sentence('[', "bindings\":[", DriverText::knexEnd),
        new Sentence('[', "bindings\\\":[", DriverText::knexEnd),
        // Prisma: the object of the call, with the values in it, up to the blank line
        new Sentence('{', "` invocation", after("{\n", CODE), (s, from) -> s.seek("\n\n", from)),
        new Sentence('{', "` invocation", after("{" + WRITTEN_BREAK, CODE), (s, from) -> s.seek(WRITTEN_BREAK + WRITTEN_BREAK, from)),
    };

    private static final char[] SIGNS = signs();

    private static char[] signs() {
        StringBuilder out = new StringBuilder();
        for (Sentence s : SENTENCES) if (out.indexOf(String.valueOf(s.sign)) < 0) out.append(s.sign);
        return out.toString().toCharArray();
    }

    /** What each one starts with, and MongoDB's fields. */
    static final String[] STARTS = starts();

    private static String[] starts() {
        Set<String> out = new LinkedHashSet<>(Arrays.asList(ObjectText.FAILING, ObjectText.CONSIDERED));
        for (Sentence s : SENTENCES) out.add(s.start);
        return out.toArray(new String[0]);
    }

    private static String hideSentence(String text, Sentence sentence, int limit) {
        Seeker s = new Seeker(text);
        Copy out = new Copy(text);
        for (int i = text.indexOf(sentence.start), at; i >= 0 && i < limit; i = text.indexOf(sentence.start, at)) {
            at = i + sentence.start.length();
            int value = sentence.value.find(s, at);
            if (value < 0 || value > text.length()) continue;
            int end = sentence.end.find(s, value);
            if (end <= value) continue;
            out.hide(value, end);
            at = end;
        }
        return out.end();
    }

    private static int keyEnd(Seeker s, int from) {
        // the parenthesis of the columns, near and on the same line
        int open = s.columns(from - 3);
        if (open < 0 || open < from - COLUMNS) return -1;
        int end = KEY_END.find(s, from);
        return end >= 0 ? end : s.lastOfLine(")", from);
    }

    /** The value may have the end of the sentence in it: the last one of the line, or else the first after it. */
    private static int entryEnd(Seeker s, int from) {
        int end = s.lastOfLine("' for key", from);
        return end < s.text.length() ? end : s.seek("' for key", from);
    }

    /** The rest of the line, unless what is there, with no quotes around it, is a name and nothing else. */
    private static int unlessNamed(Seeker s, int from) {
        String text = s.text;
        if (from < text.length() && "\"'\\".indexOf(text.charAt(from)) >= 0) return -1;
        int to = s.lineEnd(from);
        int end = s.nameEnd(from);
        boolean named = end >= to || ("\"'\\)]},;:…".indexOf(text.charAt(end)) >= 0 && StatementValues.closes(text, end));
        return named ? -1 : to;
    }

    /** The value goes up to the last {@code mark} of the text. */
    private static Place toLastOfText(char mark) {
        return (s, from) -> {
            int at = s.lastBefore(mark, s.text.length());
            return at >= from ? at : s.text.length();
        };
    }

    private static int rowEnd(Seeker s, int from) {
        String text = s.text;
        for (int at = text.indexOf(')', from); at >= 0; at = text.indexOf(')', at + 1)) {
            int after = text.startsWith(".", at + 1) ? at + 2 : at + 1;
            if (after == text.length() || "\n\"'\\]".indexOf(text.charAt(after)) >= 0) return at;
        }
        return text.length();
    }

    private static boolean isAfterQuote(char c) {
        return isSpace(c) || "\\),.:;']}".indexOf(c) >= 0;
    }

    /** The piece of a statement, in a database that says nothing after it: only one with a value in it. */
    private static int pieceEnd(Seeker s, int from) {
        int end = s.closingQuote(from);
        return s.seek("'", from) < end ? end : -1;
    }

    /** The bracket right before what only knex writes next. */
    private static int knexEnd(Seeker s, int from) {
        int uid = s.seek("__knexQueryUid", from);
        // with none between the two, looking back for each one would read the text again
        return uid < s.text.length() && s.seek("]", from) < uid ? s.lastBefore(']', uid) : -1;
    }

    /** The last {@code  into text format for } of the line. */
    private static int formatEnd(Seeker s, int from) {
        int end = s.seek("\n", from);
        if (Math.min(s.seek(BINARY, from), s.seek(TEXT, from)) >= end) return -1;
        int at = end - 1;
        while (!s.text.startsWith(BINARY, at) && !s.text.startsWith(TEXT, at)) at--;
        return at;
    }

    /**
     * The last end mark of the line, because a value may have one, or the first one further on. With none the text was
     * cut, and it goes to the end, unless EF Core hid the values itself.
     */
    private static int commandEnd(Seeker s, int from) {
        int next = s.seek(COMMAND, from);
        if (next == s.text.length()) return isWithoutValues(s.text, from) ? -1 : next;
        int last = s.lastOfRealLine(COMMAND, from);
        return last < s.text.length() ? last : next;
    }

    /** {@code @p0='?' (DbType = Int32), @p1='?']}. */
    private static boolean isWithoutValues(String text, int from) {
        int at = from;
        do {
            int name = text.startsWith("@", at) ? at + 1 : at;
            at = name;
            while (at < text.length() && StatementWords.isWordChar(text.charAt(at))) at++;
            if (at == name || !text.startsWith("='?'", at)) return false;
            at += 4;
            while (text.startsWith(" (", at)) {
                int close = at + 2;
                while (close < text.length() && text.charAt(close) != '(' && text.charAt(close) != ')') close++;
                if (!text.startsWith(")", close)) return false;
                at = close + 1;
            }
            if (text.startsWith(", ", at)) at += 2;
        } while (!text.startsWith("]", at));
        return true;
    }

    /** The last {@code (} of the line, which says what is wrong with the value and may repeat it. */
    private static int reason(Seeker s, int from) {
        int end = s.lastOfRealLine(NotAddress.SAID, from);
        return end < s.text.length() ? end : s.lastOfRealLine(" (", from);
    }

    /** What MongoDB writes after the query it could not run. */
    private static int queryEnd(Seeker s, int from) {
        int end = Math.min(s.seek("\nSort: ", from), s.seek(WRITTEN_BREAK + "Sort: ", from));
        return Math.min(end, s.seek(" planner returned error", from));
    }

    static boolean isLetter(char c) {
        return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_';
    }

    static boolean isDigit(char c) {
        return c >= '0' && c <= '9';
    }

    /** A word of SQL, or only signs. */
    private static boolean isWord(String text, int from, int to) {
        boolean word = true;
        boolean signs = true;
        for (int i = from; i < to; i++) {
            char c = text.charAt(i);
            word &= isLetter(c);
            signs &= !isLetter(c) && !isDigit(c) && c != '\'' && c != '"';
        }
        return word || signs;
    }

    /** A name: of a column, a table. */
    static boolean isName(String text, int from, int to) {
        for (int i = from; i < to; i++) if (!isNameChar(text.charAt(i))) return false;
        return true;
    }

    private static boolean isNameChar(char c) {
        return isLetter(c) || isDigit(c) || c == '.' || c == '$' || c == ' ' || c == '-';
    }

    /**
     * A space in what a database or an ORM writes: the ones of {@link Space}, and the line breaks. One by one: Java, its
     * expressions and Android's each have another list, and it changes with the version of the system.
     */
    static boolean isSpace(char c) {
        if (c < 0x80) return c == ' ' || (c >= '\t' && c <= '\r');
        return c == '\u0085' || c == '\u00a0' || c == '\u1680' || (c >= '\u2000' && c <= '\u200a') || c == '\u2028' || c == '\u2029'
                || c == '\u202f' || c == '\u205f' || c == '\u3000' || c == '\ufeff';
    }
}
