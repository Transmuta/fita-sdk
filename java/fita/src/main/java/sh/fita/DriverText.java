package sh.fita;

import java.util.HashMap;
import java.util.Map;

/**
 * What a database driver writes in a text, and that never leaves the app ({@code contract/driver_text.json}): the
 * password in a connection address ({@link AddressText}) and the values of the row in the message of an error
 * ({@code Key (email)=(ana@example.com) already exists.}). Spring and Hibernate repeat that message in theirs and in
 * the log, and so it is looked for in every text, and no option lets it through.
 *
 * <p>Beyond the contract, the lines the Postgres driver adds to its error leave whole ({@code Detail}, {@code Where}),
 * and so does the SQL, with the values, of its batch error. The statement a library repeats stays,
 * without its values ({@link StatementText}).
 *
 * <p>What says where it broke stays: the constraint, the table and the columns. It only goes forward over a text that
 * comes from outside, with no regular expression.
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
    static String clean(String text, boolean cut) {
        if (!hasSigns(text)) return text;
        String out = text;
        if (out.contains("://")) out = AddressText.hidePasswords(out);
        if (out.contains("jdbc:")) out = AddressText.hideJdbc(out);
        if (out.indexOf('\n') >= 0) out = withoutLines(out);
        if (out.contains("Batch entry ")) out = hideStatement(out, "Batch entry ", " was aborted", cut);
        if (out.contains("バッチ ")) out = hideStatement(out, "バッチ ", " はアボートしました", cut);
        // before the other statements, which would take the code after it for a number
        if (out.contains("; SQL statement:")) for (Sentence s : OF_H2) out = hideSentence(out, s);
        out = StatementText.hide(out, cut);
        // most texts have none of these signs: the sentences are only looked for with theirs
        char sign = 0;
        boolean present = false;
        for (Sentence s : SENTENCES) {
            if (s.sign != sign) {
                sign = s.sign;
                present = out.indexOf(sign) >= 0;
            }
            if (present && out.contains(s.start)) out = hideSentence(out, s);
        }
        return out.indexOf('\n') >= 0 || out.contains("\\n") ? ServerLines.hide(out) : out;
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
        return text.contains(" - ") || text.contains("Batch entry ") || text.contains(" in SQL ") || text.contains("バッチ ");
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
            out.append(text, done, from);
            done = to;
        }

        /** Up to where the text is already copied or hidden. */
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
    }

    // ----- the lines and the batch of the Postgres driver -----

    private static String withoutLines(String text) {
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

    private static final End KEY_END = upTo(") already exists", ") is not present in", ") is still referenced", ") conflicts with");
    private static final End TO_QUOTE = toLast("\"");
    private static final End TO_APOSTROPHE = toLast("'");
    private static final End TO_LAST_PARENTHESIS = (s, from) -> s.lastOf(")", from);
    private static final End TO_THE_END = (s, from) -> s.text.length();
    // how far the columns of a key go: Key (email)=(
    private static final int COLUMNS = 1000;
    // how far the value is from the start of a sentence with something in between, as a type
    private static final int BETWEEN = 300;
    // the same for Prisma, which writes lines of the app's code there
    private static final int CODE = 2000;
    // how long a word or a name is
    static final int SHORT = 300;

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
        Sentence.quoted('"', " at or near ", unless(DriverText::isWord, DriverText::nearEnd)),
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
        new Sentence('[', "[parameters: ", toLast("]")),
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
        // and the key it writes, …USERS(EMAIL NULLS FIRST) VALUES ( /* 1 */ 'ana@example.com' )"
        new Sentence('(', "( /* ", upTo(")\"", ")\\\"")),
    };

    // H2's copy of the statement, with the code of the error after it
    private static final Sentence[] OF_H2 = {
        new Sentence(':', "; SQL statement:\n", (s, from) -> s.lastOf(" [", from)),
        new Sentence('\\', "; SQL statement:\\n", (s, from) -> s.lastOf(" [", from)),
    };

    private static String hideSentence(String text, Sentence sentence) {
        Seeker s = new Seeker(text);
        Copy out = new Copy(text);
        for (int i = text.indexOf(sentence.start), at; i >= 0; i = text.indexOf(sentence.start, at)) {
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
        boolean closes = end + 1 == text.length() || !(isLetter(text.charAt(end + 1)) || isDigit(text.charAt(end + 1)) || text.charAt(end + 1) >= '\u0080');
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
    private static int nearEnd(Seeker s, int from) {
        String text = s.text;
        for (int at = text.indexOf('"', from + 1); at >= 0; at = text.indexOf('"', at + 1)) {
            if (at + 1 == text.length() || isSpace(text.charAt(at + 1)) || "\\),.:;']}".indexOf(text.charAt(at + 1)) >= 0) return at;
        }
        return text.length();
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
        return (c >= '\t' && c <= '\r') || Character.isSpaceChar(c) || c == '\ufeff';
    }
}
