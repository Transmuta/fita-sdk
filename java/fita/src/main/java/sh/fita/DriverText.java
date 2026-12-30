package sh.fita;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * What a database driver writes in a text, and that never leaves the app ({@code contract/driver_text.json}): the
 * password in a connection address ({@link AddressText}) and the values of the row in the message of an error
 * ({@code Key (email)=(ana@example.com) already exists.}). Spring and Hibernate repeat that message in theirs and in
 * the log, and so it is looked for in every text, and no option lets it through.
 *
 * <p>Beyond the contract, the lines the Postgres driver adds to its error leave whole ({@code Detail}, {@code Where}),
 * and so does the SQL, with the values, of its batch error. The statement a library repeats, or an ORM logs, stays,
 * without its values ({@link StatementText}, {@link QueryLog}).
 *
 * <p>What says where it broke stays: the constraint, the table and the columns. It only goes forward over a text that
 * comes from outside.
 */
final class DriverText {
    private DriverText() {}

    // the driver's line of the detail and that of the context ("Where"), in the languages it speaks
    private static final String[] VALUE_LINES = {
        "Detail", "Where", "Detalhe", "Onde", "Wobei", "Détail", "Où", "Dettaglio", "Dove", "Szczegóły", "Gdzie", "Kde",
        "Подробности", "Где", "Подробност", "Където", "Detalji", "Gde", "Ayrıntı", "詳細", "場所", "详细", "在位置",
    };
    // what comes after them: another line of the driver, the stack, or what Hibernate and Spring add
    private static final String[] AFTER_LINE = {
        "\n  Hint: ", "\n  Position: ", "\n\tat ", "\n\t... ", "\nCaused by: ", "\n\tSuppressed: ", "] [", "; nested exception is ",
    };

    /**
     * The text without the passwords and the values. {@code cut}: the text was cut, and the end of the phrase of a
     * batch may be in the part that is missing.
     */
    static String clean(String text, boolean cut, Known known) {
        return Edits.keepBoth(hidePasswords(text), CommandLog::elixirEdits,
                (it, elixir) -> Edits.keepBoth(it, CommandLog::edits, (rest, command) -> cleanRest(rest, cut, known, elixir || command)));
    }

    private static String cleanRest(String text, boolean cut, Known known, boolean hasLog) {
        if (!known.query) return read(text, cut, known, hasLog);
        // a text that is only a row goes first: a value in it could be taken for the start of a query
        String row = QueryLog.hideRow(text);
        return row != null ? row : QueryLog.hideOpening(read(text, cut, known, hasLog));
    }

    /** The text without the password of an address. */
    static String hidePasswords(String text) {
        String out = text.contains("://") ? AddressText.hidePasswords(text) : text;
        return out.contains("jdbc:") ? AddressText.hideJdbc(out) : out;
    }

    /**
     * What comes first is what the text is, and the rules read it in that order. But where a statement ends is not always
     * certain: a value may have a quote nobody escaped, or a database's error in it, and a text may be many logs, one after
     * the other. So each rule also reads, alone, the text as it came, and what any of the readings hides is hidden.
     */
    private static String read(String from, boolean cut, Known said, boolean hasLog) {
        String text = from.indexOf('\n') >= 0 ? withoutLines(from) : from;
        // the lines that left may be the ones that say which database it is
        Known known = text.equals(from) ? said : new Known(isMysql(from, said), said.query, said.gorm);
        String inOrder = inOrder(text, cut, known);
        // most texts have neither a value nor a statement, and are read once
        if (inOrder.equals(text) && !StatementText.hasFirstWord(text)) return text;
        return Edits.hideAny(text, it -> {
            boolean mysql = isMysql(it, known);
            String first = it.equals(text) ? inOrder : inOrder(it, cut, known);
            String told = hideSentences(it, 0);
            boolean joined = hasLog || !inOrder.equals(text);
            List<Edits.Reading> readings = new ArrayList<>(List.of(
                    new Edits.Reading(it, first),
                    new Edits.Reading(it, StatementText.hide(it, cut, mysql, null)),
                    new Edits.Reading(it, StatementText.hideToLastError(it, cut, mysql)),
                    new Edits.Reading(it, told),
                    new Edits.Reading(it, QueryLog.hideAfterLeads(it, known, mysql)),
                    new Edits.Reading(it, QueryLog.hideEachStatement(it, known, mysql, joined))));
            // as though the statements with more words before the table weren't any: what follows them may be read otherwise
            String plainer = StatementStart.blankWords(it);
            if (!plainer.equals(it)) readings.add(new Edits.Reading(plainer, inOrder(plainer, cut, known)));
            // a value in a sentence may have `params: [` in it, which takes what is after it, a query with values too
            String blank = Edits.blankHidden(it, told);
            if (!blank.equals(it)) readings.add(new Edits.Reading(blank, inOrder(blank, cut, known)));
            // in standard SQL a backslash escapes nothing: the quote after it closes the value
            String standard = it.replace("\\'", "x'");
            if (!standard.equals(it)) {
                readings.add(new Edits.Reading(standard, inOrder(standard, cut, known)));
                readings.add(new Edits.Reading(standard, StatementText.hide(standard, cut, mysql, null)));
                readings.add(new Edits.Reading(standard, StatementText.hideToLastError(standard, cut, mysql)));
                readings.add(new Edits.Reading(standard, QueryLog.hideEachStatement(standard, known, mysql, joined)));
                String both = StatementStart.blankWords(standard);
                if (!both.equals(standard)) readings.add(new Edits.Reading(both, inOrder(both, cut, known)));
            }
            return readings;
        });
    }

    /** It only matters where there is something between double quotes. */
    private static boolean isMysql(String text, Known known) {
        return text.indexOf('"') >= 0 && (known.mysql || (MYSQL.matcher(text).find() && !NOT_MYSQL.matcher(text).find()));
    }

    private static String inOrder(String text, boolean cut, Known known) {
        if (!known.query) return once(text, cut, known);
        // knowing the logger never hides less: its rules read what is left of the text after all the others
        return once(once(text, cut, new Known(known.mysql, false, known.gorm)), cut, known);
    }

    private static String once(String text, boolean cut, Known known) {
        if (!hasSigns(text)) return QueryLog.hide(text, known, false, null);
        String out = text;
        boolean mysql = isMysql(text, known);
        if (out.contains("Batch entry ")) out = hideStatement(out, "Batch entry ", " was aborted", cut);
        if (out.contains("バッチ ")) out = hideStatement(out, "バッチ ", " はアボートしました", cut);
        // before the other statements, which would take the code after it for a number
        if (out.contains("; SQL statement:")) for (Sentence s : OF_H2) out = hideSentence(out, s, 0);
        out = StatementText.found(JvmLogs.hide(out, known.query), mysql);
        // What comes first is what the text is: a query in the value of a sentence is not one, nor a sentence in the value
        // of a query. So a query after a sentence waits for the sentences before it.
        int[] rest = {0};
        out = hideQueries(out, cut, known, mysql, of -> {
            SentenceStarts starts = new SentenceStarts(of);
            return (from, to) -> {
                boolean after = starts.next(from) < to;
                if (after) rest[0] = Math.max(rest[0], of.length() - to);
                return after;
            };
        });
        if (rest[0] > 0) out = hideQueries(hideSentences(out, rest[0]), cut, known, mysql, null);
        out = hideSentences(out, 0);
        return out.indexOf('\n') >= 0 || out.contains("\\n") ? ServerLines.hide(out) : out;
    }

    private static String hideQueries(String text, boolean cut, Known known, boolean mysql, StatementText.Sentences sentences) {
        // before anything reads the statement in it as one of a sentence
        String out = QueryFields.hide(text, mysql, sentences);
        out = StatementText.hide(out, cut, mysql, sentences);
        return QueryLog.hide(out, known, mysql, sentences);
    }

    /** The sentences with which a driver repeats a value: the ones that start before the last {@code rest} characters. */
    private static String hideSentences(String text, int rest) {
        String out = text;
        if (out.contains("failingDocumentId") || out.contains("consideredValue")) out = hideConsidered(out, rest);
        if (out.contains(NOT_ADDRESS)) out = hideNotAddress(out, rest);
        // most texts have none of these signs: the sentences are only looked for with theirs
        char sign = 0;
        boolean present = false;
        for (Sentence s : SENTENCES) {
            if (s.sign != sign) {
                sign = s.sign;
                present = out.indexOf(sign) >= 0;
            }
            if (present && out.contains(s.start)) out = hideSentence(out, s, rest);
        }
        return out;
    }

    /** Where the next sentence starts, from a place on, which only goes forward. */
    private static final class SentenceStarts {
        private final String text;
        private final Seeker seek;
        // most texts have no query, and do not need them looked for
        private List<String> starts;
        private int line;
        private int next = -1;

        SentenceStarts(String text) {
            this.text = text;
            seek = new Seeker(text);
        }

        int next(int at) {
            if (starts == null) {
                starts = new ArrayList<>();
                for (String start : STARTS) if (text.contains(start)) starts.add(start);
                // Python's, whose value comes before it: from the start of its line
                int address = text.indexOf(NOT_ADDRESS);
                line = address < 0 ? text.length() : text.lastIndexOf('\n', address) + 1;
            }
            if (next < at) {
                next = line < at ? text.length() : line;
                for (String start : starts) next = Math.min(next, seek.seek(start, at));
            }
            return next;
        }
    }

    /** What else is known of a text besides what is written in it. */
    static final class Known {
        static final Known NOTHING = new Known(false, false, false);
        /** The error is MySQL's or MariaDB's. */
        final boolean mysql;
        /** The logger is the one of an ORM's queries. */
        final boolean query;
        /** It is what GORM logs: the values it writes are between double quotes, where its names are not. */
        final boolean gorm;

        Known(boolean mysql, boolean query) {
            this(mysql, query, false);
        }

        Known(boolean mysql, boolean query, boolean gorm) {
            this.mysql = mysql;
            this.query = query;
            this.gorm = gorm;
        }
    }

    /** The text says that the database is MySQL or MariaDB, where what is between double quotes is a text. */
    private static final Pattern MYSQL = Pattern.compile("(?i:error in your SQL syntax|my_?sql|mariadb"
            + "|(?<![a-z0-9_])(?:error [0-9]{4} \\([a-z0-9_]{5}\\)|SQLSTATE\\[[a-z0-9_]{5}\\]: [^\\n:]{1,100}: [1-9][0-9]{3} |SQLSTATE\\[42S[0-9]{2}\\]"
            + "|ER_[a-z]{2,30}_|Unknown column '|Duplicate entry '))");
    private static final Pattern NOT_MYSQL = Pattern.compile("\\[Microsoft\\]|(?<![A-Za-z0-9_])ORA-[0-9]");

    // what MongoDB puts in errInfo when a document does not pass the collection's validation
    private static final Pattern CONSIDERED = Pattern.compile("(?:failingDocumentId|consideredValues?)(?:\\\\*[\"'])?["
            + StatementStart.SPACES + "]{0,20}(?:=>|[:=])[" + StatementStart.SPACES + "]{0,20}");

    private static String hideConsidered(String text, int rest) {
        Copy out = new Copy(text);
        Matcher m = CONSIDERED.matcher(text);
        for (int at = 0; at <= text.length() && m.find(at) && m.end() <= text.length() - rest; ) {
            at = ObjectText.endOfValue(text, m.end());
            if (at > m.end()) out.hide(m.end(), at);
        }
        return out.end();
    }

    // what Python says of an address, where the value comes before the sentence: 'ana' does not appear to be an IPv4 or …
    private static final String NOT_ADDRESS = " does not appear to be an IPv4 or IPv6 ";
    private static final Pattern QUOTED = Pattern.compile("(?:^|[^A-Za-z0-9_])b?(['\"])");

    private static String hideNotAddress(String text, int rest) {
        Copy out = new Copy(text);
        for (int i = text.indexOf(NOT_ADDRESS), at = 0; i >= 0; i = text.indexOf(NOT_ADDRESS, at)) {
            // the start of its line, or the end of the one before it: no further back, or a long text would cost its square
            int line = i;
            while (line > at && text.charAt(line - 1) != '\n') line--;
            at = i + NOT_ADDRESS.length();
            // asyncpg's, whose sentence has the value twice
            if (text.substring(line, i).contains("invalid input for query argument $")) continue;
            int start = i;
            while (start > line && isDigit(text.charAt(start - 1))) start--;
            if (start < i) out.hide(start, i);
            else if (i > line) hideQuoted(text, line, i, rest, out);
        }
        return out.end();
    }

    /** From the first quote of the line that opens a value, which may have others inside, to the one before {@code to}. */
    private static void hideQuoted(String text, int line, int to, int rest, Copy out) {
        int base = Math.max(0, line - 1);
        Matcher m = QUOTED.matcher(text.substring(base, to));
        while (m.find()) {
            int start = base + m.end();
            if (rest > 0 && start > text.length() - rest) return;
            if (text.charAt(start - 1) == text.charAt(to - 1) && start < to - 1) {
                out.hide(start, to - 1);
                return;
            }
        }
    }

    /** Most texts have none of the signs of what is looked for here, and cost one look. */
    private static boolean hasSigns(String text) {
        for (int i = 0; i < text.length(); i++) {
            switch (text.charAt(i)) {
                case ':': case '\'': case '"': case '`': case '(': case '{': case '[': case '\n': case '\\': case '$':
                    return true;
                default:
            }
        }
        return text.contains(" - ") || text.contains("Batch entry ") || text.contains(" in SQL ") || text.contains("バッチ ") || text.contains(NOT_ADDRESS)
                || text.contains("failingDocumentId") || text.contains("consideredValue");
    }

    /** A text being copied, with the pieces to hide, in order, replaced. */
    static final class Copy {
        private final String text;
        private StringBuilder out;
        private int done;

        Copy(String text) {
            this.text = text;
        }

        void hide(int from, int to) {
            skip(from, to);
            out.append(Redact.REDACTED);
        }

        void skip(int from, int to) {
            if (out == null) out = new StringBuilder(text.length());
            if (from > done) out.append(text, done, from);
            done = to;
        }

        String end() {
            return out == null ? text : out.append(text, done, text.length()).toString();
        }
    }

    /**
     * The search of one text, which only goes forward: a mark already found further on, or that is in no other place,
     * is not looked for again. Without this, a text with the same beginning thousands of times would be read to the
     * end each time.
     */
    static final class Seeker {
        final String text;
        private final Map<String, Integer> found = new HashMap<>();
        // the last one of a mark, and the next: lastUpTo
        private final Map<String, int[]> before = new HashMap<>();

        Seeker(String text) {
            this.text = text;
        }

        /** Where {@code mark} is from {@code from} on, or the end of the text. */
        int seek(String mark, int from) {
            Integer known = found.get(mark);
            if (known != null && known >= from) return known;
            int at = text.indexOf(mark, from);
            if (at < 0) at = text.length();
            found.put(mark, at);
            return at;
        }

        /**
         * Where the last {@code mark} that starts up to {@code to} is, or -1: it goes forward from the one found before,
         * and never reads back.
         */
        int lastUpTo(String mark, int to) {
            int[] last = before.computeIfAbsent(mark, m -> new int[] {-1, text.indexOf(m)});
            while (last[1] >= 0 && last[1] <= to) {
                last[0] = last[1];
                last[1] = text.indexOf(mark, last[1] + 1);
            }
            return last[0];
        }

        private int quote = -1;

        /** The next quote from {@code from} on that closes a piece of the query, which can have quotes of its own. */
        int seekNearEnd(int from) {
            if (quote < from) quote = nearEnd(text, from);
            return quote;
        }

        /** The last {@code mark} from {@code from} on, or the end of the text. */
        int lastOf(String mark, int from) {
            int at = text.lastIndexOf(mark);
            return at >= from ? at : text.length();
        }

        /** The line break from {@code from} on, or the end of the text. A text shown as code has it as {@code \\n}. */
        int seekBreak(int from) {
            return Math.min(seek("\n", from), seek("\\n", from));
        }

        /** The last {@code mark} of the line of {@code from}, or the end of the text: a value may have a line break. */
        int lastOfLine(String mark, int from) {
            for (int at = seekBreak(from) - 1; at >= from; at--) if (text.startsWith(mark, at)) return at;
            return text.length();
        }

        /** The same, where only a real line break ends the line, and not one written as {@code \\n}. */
        int lastWritten(String mark, int from) {
            for (int at = seek("\n", from) - 1; at >= from; at--) if (text.startsWith(mark, at)) return at;
            return text.length();
        }
    }

    // ----- the lines and the batch of the Postgres driver -----

    static String withoutLines(String text) {
        Copy out = new Copy(text);
        for (int line = text.indexOf('\n'); line >= 0; line = text.indexOf('\n', line + 1)) {
            if (!isValueLine(text, line + 1)) continue;
            int end = line + 1;
            while (end < text.length() && !startsWithAny(text, end, AFTER_LINE)) end++;
            out.skip(line > 0 && text.charAt(line - 1) == '\r' ? line - 1 : line, end);
            line = end - 1;
        }
        return out.end();
    }

    private static boolean isValueLine(String text, int line) {
        int at = line;
        while (at < text.length() && text.charAt(at) == ' ') at++;
        if (at == line) return false; // the driver indents its lines
        for (String label : VALUE_LINES) {
            if (!text.startsWith(label, at)) continue;
            int end = at + label.length();
            // French writes the colon after a space, and Chinese has its own
            if (end < text.length() && text.charAt(end) == ' ') end++;
            if (end < text.length() && (text.charAt(end) == ':' || text.charAt(end) == '：')) return true;
        }
        return false;
    }

    private static boolean startsWithAny(String text, int at, String[] marks) {
        char c = text.charAt(at);
        for (String mark : marks) if (c == mark.charAt(0) && text.startsWith(mark, at)) return true;
        return false;
    }

    /** {@code Batch entry 0 insert into … was aborted}: the SQL after the number. */
    private static String hideStatement(String text, String start, String end, boolean cut) {
        Copy out = new Copy(text);
        for (int i = text.indexOf(start); i >= 0; ) {
            int value = text.indexOf(' ', i + start.length()) + 1;
            if (value == 0) break;
            int to = text.indexOf(end, value);
            if (to < 0 && !cut) break;
            if (to < 0) to = text.length();
            out.hide(value, to);
            i = text.indexOf(start, to);
        }
        return out.end();
    }

    // ----- the sentences of the databases -----

    /** Where the value that starts at {@code from} ends, or -1 when it is not one. */
    private interface End {
        int find(Seeker s, int from);
    }

    /** A character the sentence has, what comes before the value and where the value ends. */
    private static final class Sentence {
        final char sign;
        final String start;
        final End end;
        String then; // after the start comes a type and then this, not far: for type integer: "
        int within = BETWEEN;
        char quote; // the one that opens the value, which a text shown as code has after a backslash

        Sentence(char sign, String start, End end) {
            this.sign = sign;
            this.start = start;
            this.end = end;
        }

        /** One whose value is between quotes, which are also its sign. */
        static Sentence quoted(char quote, String start, End end) {
            Sentence sentence = new Sentence(quote, start, end);
            sentence.quote = quote;
            return sentence;
        }

        /** {@code column "…" does not exist}: a name stays, and the value of who mixed up the quotes does not. */
        static Sentence missing(String what) {
            return quoted('"', what + " ", unless(DriverText::isName, upToQuote(" does not exist")));
        }

        /** What Postgres expected of a JSON, and what it found. */
        static Sentence expected(String what) {
            return quoted('"', "Expected " + what + ", but found ", TO_QUOTE);
        }

        Sentence then(String mark) {
            then = mark;
            return this;
        }

        Sentence within(int length) {
            within = length;
            return this;
        }
    }

    /** The value goes up to the first of {@code marks}. Without one, it is not a value. */
    private static End upTo(String... marks) {
        return (s, from) -> {
            int end = s.text.length();
            for (String mark : marks) end = Math.min(end, s.seek(mark, from));
            return end < s.text.length() ? end : -1;
        };
    }

    /** The same, for a value between double quotes, which may have a backslash before them. */
    private static End upToQuote(String after) {
        return upTo('"' + after, "\\\"" + after);
    }

    /** The value goes up to the last {@code mark} of the line. */
    private static End toLast(String mark) {
        return (s, from) -> s.lastOfLine(mark, from);
    }

    /** The same, where the value is written with its line breaks as {@code \\n}, and only a real one ends the line. */
    private static End toLastWritten(String mark) {
        return (s, from) -> s.lastWritten(mark, from);
    }

    private static final End TO_BRACKET = toLastWritten(" (");

    /** The value goes up to the last {@code " ("} of the line, which says what is wrong with it, and may repeat the value. */
    private static int toReason(Seeker s, int from) {
        int at = s.lastWritten(NOT_ADDRESS, from);
        return at < s.text.length() ? at : TO_BRACKET.find(s, from);
    }

    /** What may be there and is not a value: a word of SQL, the name of a column. */
    private interface Kept {
        boolean test(String text, int from, int to);
    }

    private static End unless(Kept kept, End end) {
        return (s, from) -> {
            int to = end.find(s, from);
            return to - from <= SHORT && kept.test(s.text, from, to) ? -1 : to;
        };
    }

    private static final String COMMAND_TYPE = "], CommandType='";
    private static final Pattern NO_VALUES = Pattern.compile("(?:@?[A-Za-z0-9_]{1,100}='\\?'(?: \\([^()]{0,100}\\))*(?:, )?){1,300}\\]");

    /**
     * EF Core's: the last end mark of the line, because a value may have one, or the first one further on. With none the
     * text was cut, and it goes to the end, unless EF Core hid the values itself: {@code @p='?'}.
     */
    private static int toCommandType(Seeker s, int from) {
        int next = s.seek(COMMAND_TYPE, from);
        if (next == s.text.length()) return NO_VALUES.matcher(s.text).region(from, next).lookingAt() ? -1 : next;
        int last = s.lastWritten(COMMAND_TYPE, from);
        return last < s.text.length() ? last : next;
    }

    private static final String[] FORMATS = {" into binary format for ", " into text format for "};

    /** Go's pgx: up to the last of its two ends of the line. */
    private static int toFormat(Seeker s, int from) {
        int last = -1;
        for (String mark : FORMATS) {
            if (s.seek(mark, from) < s.seek("\n", from)) last = Math.max(last, s.lastWritten(mark, from));
        }
        return last;
    }

    private static final End KEY_END = upTo(") already exists", ") is not present in", ") is still referenced", ") conflicts with");
    private static final End TO_QUOTE = toLast("\"");
    private static final End TO_APOSTROPHE = toLast("'");
    private static final End TO_LAST_PARENTHESIS = (s, from) -> s.lastOf(")", from);
    private static final End TO_LAST_BRACKET = (s, from) -> s.lastOf("]", from);
    private static final End TO_THE_END = (s, from) -> s.text.length();
    // how far the columns of a key go: Key (email)=(
    private static final int COLUMNS = 1000;
    // how far the value is from the start of a sentence with something in between, as a type
    private static final int BETWEEN = 300;
    // the same for Prisma, which writes lines of the app's code there
    private static final int CODE = 2000;
    // how long a word or a name is
    static final int SHORT = 300;

    // the key H2 writes, …USERS(EMAIL NULLS FIRST) VALUES ( /* 1 */ 'ana@example.com' )"
    private static final Sentence KEY_OF_H2 = new Sentence('(', "( /* ", upTo(")\"", ")\\\""));

    // in the order of the contract, and then those of the JVM
    private static final Sentence[] SENTENCES = {
        // Postgres, in any language of the server
        new Sentence('(', ")=(", DriverText::keyEnd),
        new Sentence('(', "Failing row contains (", DriverText::rowEnd),
        Sentence.quoted('"', "invalid input syntax for ", TO_QUOTE).then(": "),
        Sentence.quoted('"', "invalid input value for ", TO_QUOTE).then(": "),
        Sentence.quoted('"', "malformed array literal: ", TO_QUOTE),
        Sentence.quoted('"', "malformed record literal: ", TO_QUOTE),
        Sentence.quoted('"', "field value out of range: ", TO_QUOTE),
        Sentence.quoted('"', "value ", upToQuote(" is out of range")),
        Sentence.quoted('"', " at or near ", unless(DriverText::isWord, (s, from) -> nearEnd(s.text, from + 1))),
        Sentence.missing("column"),
        // SQLite
        Sentence.quoted('"', "near ", unless(DriverText::isWord, upToQuote(": syntax error"))),
        Sentence.quoted('"', "unrecognized token: ", TO_QUOTE),
        // MySQL and MariaDB
        Sentence.quoted('\'', "Duplicate entry ", DriverText::entryEnd),
        Sentence.quoted('\'', "Truncated incorrect ", TO_APOSTROPHE).then(" value: "),
        Sentence.quoted('\'', " value: ", upTo("' for column", "' for function")),
        Sentence.quoted('\'', " near ", upTo("' at line ")),
        // SQL Server
        new Sentence('(', "The duplicate key value is (", (s, from) -> s.seek(").", from)),
        Sentence.quoted('\'', "varchar value ", upTo("' to data type")),
        Sentence.quoted('\'', "Truncated value: ", TO_APOSTROPHE),
        // Oracle
        new Sentence('(', "row with column values (", toLast(")")),
        // MongoDB
        new Sentence('{', "dup key: {", toLast("}")),
        // what a library adds: the parameters of the statement
        new Sentence('\n', "\nparams: ", TO_THE_END),
        new Sentence('\\', "\\nparams: ", TO_THE_END),
        new Sentence('[', "[parameters: ", toLastWritten("]")),
        // Go, in the answer of a service, about an address it could not read
        Sentence.quoted('"', "invalid port ", upToQuote(" after host")),
        Sentence.quoted('"', "invalid URL escape ", TO_QUOTE),
        // Postgres, a value that does not fit its format
        Sentence.quoted('"', "invalid value ", upTo("\" for \"", "\\\" for \\\"")),
        // Java's Postgres driver: a value of the wrong type, and the statement with a quote that never closes
        new Sentence(':', "Bad value for type ", Seeker::seekBreak).then(" : "),
        new Sentence(':', "Bad value for type timestamp/date/time: ", Seeker::seekBreak),
        new Sentence('S', " started at position ", (s, from) -> s.seek(". Expected ", from)).then(" in SQL "),
        // Laravel, in the answer of a service: it writes the values with no quotes, and the whole statement goes
        new Sentence('(', " (Connection: ", TO_LAST_PARENTHESIS).then(", SQL: "),
        new Sentence('(', " (SQL: ", TO_LAST_PARENTHESIS),
        // more of Postgres
        Sentence.missing("role"),
        Sentence.missing("database"),
        Sentence.missing("relation"),
        Sentence.quoted('"', "invalid value for parameter ", TO_QUOTE).then(": "),
        Sentence.quoted('"', " in tsquery: ", TO_QUOTE),
        Sentence.quoted('"', "time zone ", upToQuote(" not recognized")),
        // more of SQLite
        Sentence.quoted('"', "no such column: ", unless(DriverText::isName, upToQuote(" - should this be"))),
        new Sentence(':', "no such column: ", DriverText::unlessNamed),
        Sentence.quoted('\'', "bad JSON path: ", TO_APOSTROPHE),
        // more of MySQL
        Sentence.quoted('\'', "XPATH syntax error: ", TO_APOSTROPHE),
        Sentence.quoted('\'', " can't be set to the value of ", TO_APOSTROPHE),
        Sentence.quoted('\'', "Unknown column ", unless(DriverText::isName, upTo("' in '"))),
        Sentence.quoted('\'', "Unknown database ", unless(DriverText::isName, TO_APOSTROPHE)),
        // more of MongoDB
        Sentence.quoted('\'', "Failed to parse ", upTo("' in $convert")).then(" "),
        Sentence.quoted('\'', "Error parsing date string ", upTo("'; ")),
        Sentence.quoted('"', "unrecognized time zone identifier: ", TO_QUOTE),
        new Sentence('{', " with non-numeric argument: {", toLast("}")),
        new Sentence('{', " of non-numeric type. {", upTo("} has the field ")),
        new Sentence('{', "Cannot create field ", toLast("}")).then(" in element {"),
        new Sentence(':', "unknown operator: ", DriverText::unlessNamed),
        new Sentence('$', "Unknown expression ", DriverText::unlessNamed),
        Sentence.quoted('\'', "no such command: ", TO_APOSTROPHE),
        // Redis, and its client for Python
        Sentence.quoted('\'', "unknown command ", upTo("', with args beginning")),
        Sentence.quoted('`', "unknown command ", upTo("`, with args beginning")),
        Sentence.quoted('\'', "with args beginning with: ", TO_APOSTROPHE),
        Sentence.quoted('`', "with args beginning with: ", toLast("`")),
        Sentence.quoted('\'', "unknown subcommand ", upTo("'. Try ")),
        Sentence.quoted('\'', " for CONFIG SET - ", TO_APOSTROPHE),
        Sentence.quoted('\'', "Error in ACL SETUSER modifier ", upTo("': ")),
        Sentence.quoted('\'', "user_script:", TO_APOSTROPHE).then(" near "),
        new Sentence('(', "Command # ", upTo(") of pipeline caused error")).then(" ("),
        // a number that does not fit, with the expression around it, in MySQL
        Sentence.quoted('\'', " value is out of range in ", TO_APOSTROPHE),
        // what Postgres says of a JSON, without the label of its line
        Sentence.quoted('"', "Token ", upToQuote(" is invalid")),
        Sentence.expected("end of input"),
        Sentence.expected("array element or \"]\""),
        Sentence.expected("\",\" or \"]\""),
        Sentence.expected("\":\""),
        Sentence.expected("JSON value"),
        Sentence.expected("string"),
        Sentence.expected("string or \"}\""),
        Sentence.expected("\",\" or \"}\""),
        new Sentence(':', "JSON data, line ", Seeker::seekBreak).then(": "),
        // Python's asyncpg, which cuts the value: $1: 'ana' ('str' object cannot be interpreted as an integer)
        new Sentence('(', "invalid input for query argument $", DriverText::toReason).then(": "),
        // Go's pgx, which writes any value there
        new Sentence('(', "unable to encode ", DriverText::toFormat),
        Sentence.quoted('\'', "invalid UUID ", TO_APOSTROPHE),
        Sentence.quoted('"', "invalid UUID ", TO_QUOTE),
        // a piece of the statement, in a database that says nothing after it
        Sentence.quoted('"', "near ", DriverText::pieceEnd),
        // MongoDB, the query it could not run
        new Sentence(':', "error processing query: ", DriverText::toSort).then("Tree: ").within(CODE),
        // Hibernate's parameters, and what it read
        new Sentence('[', "binding parameter ", TO_LAST_BRACKET).then("- ["),
        new Sentence('[', "extracted value ", TO_LAST_BRACKET).then("-> ["),
        new Sentence('[', "extracted value ", TO_LAST_BRACKET).then("- ["),
        // EF Core's, TypeORM's, Drizzle's and knex's, in the answer or in the log of a service
        new Sentence('[', "[Parameters=[", DriverText::toCommandType),
        new Sentence('[', "-- PARAMETERS: [", toLast("]")),
        new Sentence('[', "-- params: [", toLast("]")),
        new Sentence('[', "bindings: [", DriverText::toKnexUid),
        new Sentence('[', "bindings\":[", DriverText::toKnexUid),
        new Sentence('[', "bindings\\\":[", DriverText::toKnexUid),
        // Prisma: the object of the call, with the values in it, up to the blank line
        new Sentence('{', "` invocation", (s, from) -> s.seek("\n\n", from)).then("{\n").within(CODE),
        new Sentence('{', "` invocation", (s, from) -> s.seek("\\n\\n", from)).then("{\\n").within(CODE),
        // Hibernate, about the piece of the HQL it did not understand
        Sentence.quoted('\'', " and token ", unless(DriverText::isToken, upTo("', "))),
        Sentence.quoted('\'', "token recognition error at: ", unless(DriverText::isToken, upTo("' ["))),
        Sentence.quoted('\'', " input ", unless(DriverText::isToken, upTo("', expecting ", "' expecting ", "' ["))),
        // H2: a value between double quotes, of the wrong type, too large or too long
        Sentence.quoted('"', "Column ", unless(DriverText::isName, upToQuote(" not found"))),
        Sentence.quoted('"', "Data conversion error converting ", TO_QUOTE),
        Sentence.quoted('"', "\" constant ", TO_QUOTE),
        Sentence.quoted('"', "Numeric value out of range: ", TO_QUOTE),
        Sentence.quoted('"', "Value too long for column ", TO_QUOTE).then("\": "),
        Sentence.quoted('"', "Syntax error in SQL statement ", upTo("\"; SQL statement")),
        KEY_OF_H2,
        // Spring's parameters, and jOOQ's: Binding variable 2       : ana (varchar /* java.lang.String */)
        new Sentence('[', "Setting SQL statement parameter value: ", (s, from) -> Math.min(s.lastOf("], value class [", from), s.lastOf("]", from))).then(", parameter value ["),
        new Sentence('[', "The following parameters are used for ", TO_LAST_BRACKET).then(" with: [").within(CODE),
        new Sentence('(', "Binding variable ", (s, from) -> s.lastOf(" (", from)).then(": "),
        // and Hibernate's, in its logs of what it does with the query
        new Sentence('{', "Named parameters: {", (s, from) -> s.lastOf("}", from)),
        new Sentence(':', "Processing attribute `", TO_THE_END).then("` : value = "),
        new Sentence('[', "[QUOTED_STRING] ", (s, from) -> s.seek("'\n", from)).then(": '"),
        new Sentence('[', "[NUM_", (s, from) -> s.seek("'\n", from)).then(": '"),
        new Sentence('(', "processQuery() : ", TO_THE_END),
    };

    // H2's copy of the statement, with the code of the error after it
    private static final Sentence[] OF_H2 = {
        KEY_OF_H2,
        new Sentence(':', "; SQL statement:\n", (s, from) -> s.lastOf(" [", from)),
        new Sentence('\\', "; SQL statement:\\n", (s, from) -> s.lastOf(" [", from)),
    };

    // the beginnings of a sentence. Hibernate's and H2's shortest ones are words of a query too, and say nothing alone
    private static final List<String> STARTS = starts();

    private static List<String> starts() {
        List<String> out = new ArrayList<>(List.of("failingDocumentId", "consideredValue"));
        Set<String> common = Set.of(" and token ", " input ", "Column ", "\" constant ", KEY_OF_H2.start, "[NUM_");
        for (Sentence s : SENTENCES) if (!common.contains(s.start) && !out.contains(s.start)) out.add(s.start);
        return out;
    }

    private static String hideSentence(String text, Sentence sentence, int rest) {
        Seeker s = new Seeker(text);
        Copy out = new Copy(text);
        int limit = text.length() - rest;
        for (int i = text.indexOf(sentence.start), at; i >= 0 && i < limit; i = text.indexOf(sentence.start, at)) {
            at = i + sentence.start.length();
            int value = valueOf(s, sentence, at);
            int end = value < 0 ? -1 : sentence.end.find(s, value);
            if (value < 0 || end <= value) continue;
            out.hide(value, end);
            at = end;
        }
        return out.end();
    }

    /** Where the value starts, after the start of the sentence, or -1. */
    private static int valueOf(Seeker s, Sentence sentence, int from) {
        int at = from;
        if (sentence.then != null) {
            at = s.seek(sentence.then, from) + sentence.then.length();
            if (at - from > sentence.within || at > s.text.length()) return -1;
        }
        if (sentence.quote == 0) return at;
        while (at < s.text.length() && s.text.charAt(at) == '\\') at++;
        return at < s.text.length() && s.text.charAt(at) == sentence.quote ? at + 1 : -1;
    }

    /** The rest of the line, unless what is there, with no quotes around it, is a name and nothing else. */
    private static int unlessNamed(Seeker s, int from) {
        String text = s.text;
        if (from < text.length() && "\"'\\".indexOf(text.charAt(from)) >= 0) return -1;
        int to = s.seekBreak(from);
        int end = from;
        while (end < to && isInName(text.charAt(end))) end++;
        if (end == to) return -1;
        boolean closes = end + 1 == text.length() || !StatementValues.isInValue(text.charAt(end + 1));
        return closes && "\"'\\)]},;:…".indexOf(text.charAt(end)) >= 0 ? -1 : to;
    }

    private static int keyEnd(Seeker s, int from) {
        // the parenthesis of the columns, near and on the same line
        int open = s.lastUpTo(" (", from - 5);
        if (open < Math.max(0, from - COLUMNS) || s.lastUpTo("\n", from - 4) > open) return -1;
        int end = KEY_END.find(s, from);
        return end >= 0 ? end : s.lastOfLine(")", from);
    }

    private static int rowEnd(Seeker s, int from) {
        String text = s.text;
        for (int at = text.indexOf(')', from); at >= 0; at = text.indexOf(')', at + 1)) {
            int after = text.startsWith(".", at + 1) ? at + 2 : at + 1;
            if (after == text.length() || "\n\"'\\]".indexOf(text.charAt(after)) >= 0) return at;
        }
        return text.length();
    }

    /** The value may have the end of the sentence in it, and a line break. */
    private static int entryEnd(Seeker s, int from) {
        int end = s.lastOfLine("' for key", from);
        return end < s.text.length() ? end : s.seek("' for key", from);
    }

    /** The quote that closes a piece of the query, which can have quotes of its own. */
    private static int nearEnd(String text, int from) {
        for (int at = text.indexOf('"', from); at >= 0; at = text.indexOf('"', at + 1)) {
            if (at + 1 == text.length() || isSpace(text.charAt(at + 1)) || "\\),.:;']}".indexOf(text.charAt(at + 1)) >= 0) return at;
        }
        return text.length();
    }

    /** Only a piece with a quote in it, or cut in the middle, has a value. */
    private static int pieceEnd(Seeker s, int from) {
        int to = s.seekNearEnd(from);
        return s.seek("'", from) < to ? to : -1;
    }

    private static int toSort(Seeker s, int from) {
        return Math.min(Math.min(s.seek("\nSort: ", from), s.seek("\\nSort: ", from)), s.seek(" planner returned error", from));
    }

    /** The bracket right before what only knex writes next. */
    private static int toKnexUid(Seeker s, int from) {
        int uid = s.seek("__knexQueryUid", from);
        return uid < s.text.length() ? s.lastUpTo("]", uid) : -1;
    }

    /** Where the line of {@code from} ends. */
    static int lineEnd(String text, int from) {
        int end = text.indexOf('\n', from);
        return end < 0 ? text.length() : end;
    }

    /** A word of SQL, or only signs. */
    private static boolean isWord(String text, int from, int to) {
        boolean word = true;
        boolean signs = true;
        for (int i = from; i < to; i++) {
            char c = text.charAt(i);
            boolean letter = isLetter(c);
            word &= letter;
            signs &= !letter && !isDigit(c) && c != '\'' && c != '"';
        }
        return word || signs;
    }

    private static boolean isToken(String text, int from, int to) {
        return isWord(text, from, to) || (to - from == 5 && text.startsWith("<EOF>", from));
    }

    static boolean isName(String text, int from, int to) {
        for (int i = from; i < to; i++) if (!isInName(text.charAt(i))) return false;
        return true;
    }

    private static boolean isInName(char c) {
        return isLetter(c) || isDigit(c) || ".$ -".indexOf(c) >= 0;
    }

    static boolean isLetter(char c) {
        return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_';
    }

    static boolean isDigit(char c) {
        return c >= '0' && c <= '9';
    }

    static boolean isSpace(char c) {
        return (c >= '\t' && c <= '\r') || c == '\u0085' || Character.isSpaceChar(c) || c == '\ufeff';
    }
}
