package sh.fita.android;

/**
 * The queries an ORM logs, without the values in them ({@code contract/driver_text.json}, {@code query_logs}): the query
 * stays, and its parameters, written after it, leave, with the values the app wrote by hand.
 *
 * <p>What says that a text is one of them is its shape: what the ORM writes before the query ({@link QueryLeads}), or a
 * whole statement at the beginning of the text or of a line ({@link WholeStatement}). {@code User Load balancer (2ms)}
 * and {@code args=(1, 2)} are the app's own words.
 */
final class QueryLog {
    static final String ALIAS = "; alias=";
    static final String ARGS = "; args=";
    // what is not the end of a statement when it is after a dash: a - b and
    private static final String[] IN_QUERY = {"and", "or", "from", "as", "then", "where", "order", "group", "limit"};

    // the colours of a terminal, also written out: Rails, GORM and TypeORM put them in the middle of the query
    private static final String[] ESCAPES = {"\u001b", "\\u001b", "\\x1b", "\\e", "\\033"};
    private static final int COLOR = 20;
    // how long a quote is, with its backslashes
    private static final int MARK = 12;
    // what a row may start with, besides a quote, a number and a call
    private static final String[] IN_ROW = {"None", "True", "False", "nil", "null", "true", "false"};

    private final String text;
    private final boolean isQuery;
    private final boolean gorm;
    private final StatementWords words;
    private final QueryStarts starts;
    private final StatementValues values;
    private final DriverText.Seeker lines;
    private final Ahead callers = new Ahead(this::nextCaller);
    private final Ahead dashes = new Ahead(this::nextDash);
    private final Ahead said = new Ahead(this::nextSaid);
    private final Ahead binds = new Ahead(this::nextBinds);
    private final Ahead args = new Ahead(this::nextArgs);
    private boolean found;

    private QueryLog(String text, Known known) {
        this.text = text;
        isQuery = known.query;
        gorm = known.gorm;
        words = new StatementWords(text);
        starts = new QueryStarts(text, isQuery);
        values = new StatementValues(text, known.mysql);
        lines = new DriverText.Seeker(text);
    }

    /** {@code known.query} is when the logger's name says that the text is one ({@link QueryFields#isLogger}). */
    static String hide(String text, Known known, FirstSentence order) {
        return hide(text, known, order, false);
    }

    /** Only what something before the query or the parameters says that is one, and never a statement alone. */
    static String hideLeads(String text, Known known) {
        return hide(text, known, null, true);
    }

    private static String hide(String text, Known known, FirstSentence order, boolean onlyLeads) {
        if (!known.query && !mayBe(text)) return text;
        String plain = withoutColors(text);
        QueryLog log = new QueryLog(plain, known);
        log.read(order == null ? null : order.new In(plain), onlyLeads);
        // the colours only leave a text that is known to be of a query
        return log.found ? log.values.end() : text;
    }

    /**
     * The values of every whole statement of the text, and not only of the first: errors come one inside another, and a
     * log may have many. {@code joined} is when the text has something of a database's already: only then does a {@code
     *  - } or a {@code ; } start another one, as in an app's own {@code job 7 - insert …} it does not.
     */
    static String hideEach(String text, Known known, boolean joined) {
        if (!mayBe(text)) return text;
        QueryLog log = new QueryLog(text, known.withoutQuery());
        log.readEach(new WholeStatement(text, joined));
        return log.values.end();
    }

    /** Is the text one that is worth reading? It has the word of a statement, or of what an ORM writes around one. */
    private static boolean mayBe(String text) {
        for (int at = 0; at < text.length(); at++) if (mayBe(text, at)) return true;
        return false;
    }

    private static boolean mayBe(String text, int at) {
        switch (text.charAt(at)) {
            case 's': case 'S': return is(text, at, "select") || is(text, at, "syntax error");
            case 'i': case 'I': return is(text, at, "insert");
            case 'u': case 'U': return is(text, at, "update");
            case 'd': case 'D': return is(text, at, "delete") || isWord(text, at, "do");
            case 'r': case 'R': return is(text, at, "replace");
            case 'm': case 'M': return is(text, at, "merge") || (is(text, at, "ms)") && at > 0 && DriverText.isDigit(text.charAt(at - 1)));
            case 'w': case 'W': return isWord(text, at, "with");
            case 'c': case 'C': return is(text, at, "cast(") || isWord(text, at, "call") || isWord(text, at, "create");
            case 'a': case 'A': return is(text, at, "args=") || isWord(text, at, "alter");
            case 'e': case 'E': return is(text, at, "execut");
            case 'q': case 'Q': return is(text, at, "query");
            case 'h': case 'H': return is(text, at, "hibernate");
            case '.': return at + 6 <= text.length() && text.startsWith(") ", at + 4) && isTime(text, at + 1);
            case '[': return is(text, at, "[rows:");
            case ']': return is(text, at, "] [") || is(text, at, "] (") || is(text, at, "] {");
            default: return false;
        }
    }

    private static boolean isTime(String text, int at) {
        for (int i = at; i < at + 3; i++) if (!DriverText.isDigit(text.charAt(i))) return false;
        return true;
    }

    private static boolean is(String text, int at, String mark) {
        return text.regionMatches(true, at, mark, 0, mark.length());
    }

    private static boolean isWord(String text, int at, String word) {
        int end = at + word.length();
        return is(text, at, word) && end < text.length() && DriverText.isSpace(text.charAt(end));
    }

    /** Up to the first query that comes after a sentence, which is read before it. */
    private void read(FirstSentence.In sentences, boolean onlyLeads) {
        // what comes first is what the text is: what looks like a query further on may be in a value, which anybody writes
        int first = starts.next(0);
        int at = 0;
        if (!onlyLeads && isQuery && first > 0 && starts.isAtStart()) {
            at = hideQuery(0, null, false, gorm, true);
        } else if (!onlyLeads) {
            int whole = new WholeStatement(text).find(0);
            if (whole < first && !isAfter(sentences, 0, whole)) at = hideQuery(whole, null, true, gorm, true);
        }
        for (int lead = starts.next(at); lead < text.length(); lead = starts.next(at)) {
            if (isAfter(sentences, at, lead)) return;
            QueryLeads.Kind kind = starts.kind();
            int end = starts.end();
            if (kind == QueryLeads.Kind.PARAMETERS) {
                found = true;
                at = coverGroup(end, lineOf(end));
                continue;
            }
            Ahead parameters = kind == QueryLeads.Kind.SEQUELIZE ? binds : kind == QueryLeads.Kind.DJANGO ? args : null;
            at = hideQuery(end, parameters, false, gorm || starts.isGorm(), false);
        }
    }

    /** Each one ends where the driver says something, at the start of a log, or at the quote it is between. */
    private void readEach(WholeStatement whole) {
        for (int at = whole.find(0), to; at < text.length(); at = whole.find(Math.max(to, at + 1))) {
            int quote = quoteAround(at);
            int end = at;
            do {
                to = Math.min(Math.min(quote, starts.next(end)), Math.min(callers.next(end), Math.min(dashes.next(end), said.next(end))));
                if (to < end) break;
                end = values.hideLog(at, end, to, gorm);
            } while (end > to);
        }
    }

    /** Where the quote right before {@code at} closes, with the backslashes it has, or the end of the text. */
    private int quoteAround(int at) {
        if (at == 0 || "\"'`".indexOf(text.charAt(at - 1)) < 0) return text.length();
        int mark = at - 1;
        while (mark > 0 && mark > at - MARK && text.charAt(mark - 1) == '\\') mark--;
        int past = ObjectText.closingQuote(text, mark, at - 1);
        return past < 0 ? text.length() : past - (at - mark);
    }

    private static boolean isAfter(FirstSentence.In sentences, int from, int to) {
        return sentences != null && sentences.isBetween(from, to);
    }

    /** Is the text only the row that opens at {@code open}? {@code [app] (0.001) SELECT …} is not. */
    private static boolean isWholeRow(String text, int open) {
        int at = open + 1;
        while (at < text.length() && DriverText.isSpace(text.charAt(at))) at++;
        if (at == text.length()) return false;
        char first = text.charAt(at);
        int value = "\"'[({<-".indexOf(first) >= 0 || DriverText.isDigit(first) ? at + 1 : -1;
        for (String word : IN_ROW) if (text.startsWith(word, at)) value = at + word.length();
        if (value < 0) {
            int call = at;
            while (call < text.length() && StatementWords.isWordChar(text.charAt(call))) call++;
            if (call == at || !text.startsWith("(", call)) return false;
            value = call + 1;
        }
        int end = text.length();
        while (end > value && DriverText.isSpace(text.charAt(end - 1))) end--;
        return end > value && text.charAt(end - 1) == closerOf(text.charAt(open));
    }

    /** A text that is only a row, or the parameters alone: {@code ('ana', 41)}. Null when it is not. */
    static String hideRow(String text) {
        String shown = withoutHidden(text);
        int open = rowOf(shown);
        if (open < 0 || !isWholeRow(shown, open) || new QueryStarts(text, true).next(0) <= open) return null;
        return hideGroup(text, shown, open);
    }

    /**
     * Hides what the text of a query's logger has between the brackets it starts with: {@code [db] select …}. After
     * everything else, or a statement and a sentence further on would lose what says what they are.
     */
    static String hideOpening(String text) {
        String shown = withoutHidden(text);
        int open = rowOf(shown);
        return open < 0 || new QueryStarts(text, true).next(0) < text.length() ? text : hideGroup(text, shown, open);
    }

    private static String hideGroup(String text, String shown, int open) {
        return text.substring(0, open + 1) + Redact.REDACTED + text.substring(lastCloser(shown, open, text.length()));
    }

    /** The same length, without the brackets of what is already hidden, which open and close nothing. */
    private static String withoutHidden(String text) {
        return text.replace(Redact.REDACTED, "xxxxxxxxxx");
    }

    /**
     * Hides the values of the query that starts at {@code from}, up to where it was called from, and the {@code
     * parameters} after it. What looks like any of them inside a value is not one. {@code bare} is when nothing before
     * the query says that it is one: what comes after it may be what the driver says. {@code texts} is of {@link
     * StatementValues#hideLog}, and {@code first} is when it is before any lead: it ends at the next one.
     */
    private int hideQuery(int from, Ahead parameters, boolean bare, boolean texts, boolean first) {
        found = true;
        int at = from;
        while (true) {
            int opens = parameters == null ? text.length() : parameters.next(at);
            int to = Math.min(callers.next(at), opens);
            if (bare) to = Math.min(to, Math.min(dashes.next(at), said.next(at)));
            int next = first ? starts.next(at) : 0;
            if (next > 0) to = Math.min(to, next);
            at = values.hideLog(from, at, to, texts);
            if (at > to) continue;
            if (to == text.length() || to != opens) return to;
            if (parameters == binds) {
                values.cover(to + 2, text.length());
                return text.length();
            }
            int open = to + ARGS.length();
            int end = lineOf(open);
            int alias = end - ALIAS.length();
            while (alias > open && !text.startsWith(ALIAS, alias)) alias--;
            coverGroup(open, alias > open && isAlias(alias, end) ? alias : end);
            return end;
        }
    }

    /** Is it the database's name, which ends the line in the newer ones, and may be written in a value of the older ones? */
    private boolean isAlias(int at, int end) {
        int name = at + ALIAS.length();
        int close = name;
        while (close < end && !DriverText.isSpace(text.charAt(close)) && "'\"()[]{},;".indexOf(text.charAt(close)) < 0) close++;
        return close > name && allBlanksEnd(close) >= end;
    }

    // ----- the pieces of the text -----

    private int allBlanksEnd(int from) {
        int at = from;
        while (at < text.length() && DriverText.isSpace(text.charAt(at))) at++;
        return at;
    }

    /** Where an older SQLAlchemy's parameters open, or a row it read, at the beginning of the text of its logger; or -1. */
    private static int rowOf(String text) {
        int at = 0;
        while (at < text.length() && DriverText.isSpace(text.charAt(at))) at++;
        if (text.startsWith("Row ", at)) at += 4;
        return isOpener(text, at) ? at : -1;
    }

    private static boolean isOpener(String text, int at) {
        return at < text.length() && "[({".indexOf(text.charAt(at)) >= 0;
    }

    private static char closerOf(char open) {
        return open == '[' ? ']' : open == '(' ? ')' : '}';
    }

    /** Hides what is in the group that opens at {@code open}, up to the last closer before {@code to}: a value has them too. */
    private int coverGroup(int open, int to) {
        int end = lastCloser(text, open, to);
        values.cover(open + 1, end);
        return end;
    }

    /** The last one before {@code to} of the group that opens at {@code open}, or {@code to}. */
    private static int lastCloser(String text, int open, int to) {
        char close = closerOf(text.charAt(open));
        int end = to - 1;
        while (end > open && text.charAt(end) != close) end--;
        return end > open ? end : to;
    }

    private int lineOf(int at) {
        int end = text.indexOf('\n', at);
        return end < 0 ? text.length() : end;
    }

    // ----- what may end a query -----

    private int nextCaller(int from) {
        return StatementText.stack(lines, from, true);
    }

    private int nextSaid(int from) {
        return StatementText.nextSaid(text, from);
    }

    /** Sequelize's {@code ; "ana", 41}, whose quotes have backslashes inside a JSON. */
    private int nextBinds(int from) {
        for (int at = text.indexOf("; ", from); at >= 0; at = text.indexOf("; ", at + 1)) {
            char c = words.charAt(at + 2);
            int quote = at + 2;
            while (words.charAt(quote) == '\\') quote++;
            if (words.charAt(quote) == '"' || c == '{' || c == '[' || c == '-' || DriverText.isDigit(c) || words.isOneOf(at + 2, "null", "true", "false")) return at;
        }
        return text.length();
    }

    private int nextArgs(int from) {
        for (int at = text.indexOf(ARGS, from); at >= 0; at = text.indexOf(ARGS, at + 1)) if (isOpener(text, at + ARGS.length())) return at;
        return text.length();
    }

    /** {@code  - } and what a driver says, and not the rest of a subtraction. */
    private int nextDash(int from) {
        for (int at = text.indexOf(" - ", from); at >= 0; at = text.indexOf(" - ", at + 1)) {
            char c = words.lower(at + 3);
            if (c >= 'a' && c <= 'z' && !isSubtraction(at + 3)) return at;
        }
        return text.length();
    }

    private boolean isSubtraction(int from) {
        int end = from;
        for (; end < text.length() && isOperand(text.charAt(end)); end++) if (end > from && words.isOneOf(end, IN_QUERY)) return true;
        int next = allBlanksEnd(end);
        return next == text.length() || ",)=<>;+*/|-".indexOf(text.charAt(next)) >= 0 || words.isOneOf(next, IN_QUERY);
    }

    private static boolean isOperand(char c) {
        return StatementWords.isWordChar(c) || c == '.' || c == '"' || c == '$' || c == '?' || c == ':';
    }

    // ----- the colours -----

    static String withoutColors(String text) {
        StringBuilder out = null;
        int done = 0;
        for (int open = text.indexOf('['); open >= 0; open = text.indexOf('[', open + 1)) {
            int end = open + 1;
            while (end < text.length() && end <= open + COLOR && (DriverText.isDigit(text.charAt(end)) || text.charAt(end) == ';')) end++;
            int from = end < text.length() && (text.charAt(end) | 0x20) == 'm' ? escape(text, open) : -1;
            if (from < done) continue;
            if (out == null) out = new StringBuilder(text.length());
            out.append(text, done, from);
            done = end + 1;
        }
        return out == null ? text : out.append(text, done, text.length()).toString();
    }

    /** Where the escape that ends at {@code end} starts, or -1. */
    private static int escape(String text, int end) {
        for (String escape : ESCAPES) {
            int from = end - escape.length();
            if (from >= 0 && text.regionMatches(true, from, escape, 0, escape.length())) return from;
        }
        return -1;
    }
}
