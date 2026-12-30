package sh.fita.android;

/**
 * A whole statement at the beginning of a text or of a line, with nothing before it that says it is one ({@code
 * select * from people where id = 7}). It asks for more than {@link StatementStart}: an app also writes {@code select a
 * plan from the list} and {@code delete from cart 5 items}. The rule is in {@code contract/driver_text.json}, under
 * {@code query_logs_about}.
 */
final class WholeStatement extends StatementWords {
    // a library's error, whose statement ends where it says
    private static final String[] REPEATED = {"[SQL: ", "### SQL: ", "Failed query: "};
    // what may be before the join
    private static final String[] SIDES = {"left", "right", "full", "inner", "outer", "cross", "natural"};
    private static final int COLUMNS = 2000;
    private static final int ALIAS = 60;
    // the spaces between the start of the line and the statement
    private static final int INDENT = 4;
    private static final String BEFORE = "\n:])>|";
    // in a text with something of a database's: an error comes inside another, or in a list
    private static final String JOINED = ";,([\"'`";
    private static final String CAUSE = "caused by";

    private final Search tables = new Search('f', 'f', at -> spaceBefore(at) > 0 && space(word(at, "from")) > 0);

    private final boolean joined;

    WholeStatement(String text) {
        this(text, false);
    }

    /** {@code joined} is when a {@code ; } or a {@code  - } also starts another one. */
    WholeStatement(String text, boolean joined) {
        super(text);
        this.joined = joined;
    }

    /** Where the first one from {@code from} on starts, or the end of the text. It only goes forward. */
    int find(int from) {
        int at = nextFirstWord(from);
        while (at < text.length() && !(opensLine(at) && !isRepeated(text, at) && is(at))) at = nextFirstWord(at + 1);
        return at;
    }

    /** Is there one at the beginning of the text? */
    boolean startsOne() {
        return is(gap(0));
    }

    /** Is what comes before {@code at} what a library writes before the statement of its error? */
    static boolean isRepeated(String text, int at) {
        for (String mark : REPEATED) if (text.startsWith(mark, at - mark.length())) return true;
        return false;
    }

    /** Is there nothing before {@code at} but the start of a line, or what a logger writes ({@code DEBUG: }, {@code [db] })? */
    private boolean opensLine(int at) {
        for (int i = at; i >= at - INDENT; i--) {
            if (i == 0 || BEFORE.indexOf(text.charAt(i - 1)) >= 0 || (joined && isJoined(i))) return true;
            if (text.startsWith(DriverText.WRITTEN_BREAK, i - 2) || text.startsWith("*/", i - 2)) return true;
            if (!DriverText.isSpace(text.charAt(i - 1))) return false;
        }
        return false;
    }

    private boolean isJoined(int at) {
        char before = text.charAt(at - 1);
        return JOINED.indexOf(before) >= 0 || (before == '-' && at > 1 && DriverText.isSpace(text.charAt(at - 2)))
                || text.regionMatches(true, at - CAUSE.length(), CAUSE, 0, CAUSE.length());
    }

    private boolean is(int at) {
        switch (lower(at)) {
            case 'i': return isInsert(word(at, "insert"), this::isInserted);
            case 'r': return isReplace(word(at, "replace"), this::isInserted);
            case 'u': return isUpdated(word(at, "update"), end -> isTable(end, table -> isAliased(table, this::isSet)));
            case 'm': return isTable(then(word(at, "merge"), "into"), table -> isAliased(table, this::isSource));
            case 'd':
                return isDelete(word(at, "delete"), table -> isAliased(table, end -> isOneOf(end, "using") || isCondition(end)))
                        || isDo(word(at, "do"));
            case 'w':
                return isWith(word(at, "with"), body -> isOneOf(gap(body), "select", "insert", "update", "delete", "values"));
            case 's':
                return word(at, "select") >= 0
                        && isTable(word(tables.next(at), "from"), table -> isAliased(table, this::isClause) || isBesideTable(table, this::isValues));
            default: return false;
        }
    }

    /** What follows the table of an {@code insert}, which may have another name before it. */
    private boolean isInserted(int table) {
        if (isWritten(table)) return true;
        int from = spaced(then(table, "as"));
        for (int at = from; at >= 0 && at < from + ALIAS && (isWordChar(charAt(at)) || charAt(at) == '"'); at++) if (isWritten(at + 1)) return true;
        return false;
    }

    private boolean isWritten(int table) {
        int at = gap(table);
        if (charAt(at) == '(') at = gap(groupEnd(at, COLUMNS));
        return isOneOf(at, "values", "select", "default", "overriding", "set");
    }

    /** {@code set name =}, right there or after a join. */
    private boolean isSet(int at) {
        return isAssignment(word(at, "set")) || isJoin(at, on -> isNear(on, set -> spaceBefore(set) > 0 && isAssignment(word(set, "set"))));
    }

    /** {@code using (select}, or {@code using people on a =}: what a {@code merge} reads. */
    private boolean isSource(int at) {
        int end = word(at, "using");
        if (end < 0) return false;
        if (charAt(gap(end)) == '(') return isOneOf(gap(gap(end) + 1), "select", "values", "with");
        return isTable(end, table -> isAliased(table, on -> isOneOf(on, "on") && isNear(on + 2, equal -> charAt(equal) == '=')));
    }

    /** Is there a {@code shape} after {@code from}, near and on the same line? */
    private boolean isNear(int from, Shape shape) {
        for (int at = from + 1; at <= from + LONG + SPACES && at < text.length() && text.charAt(at - 1) != '\n'; at++) if (shape.is(at)) return true;
        return false;
    }

    /** What follows the table of a {@code select}, in a statement and not in a sentence. */
    private boolean isClause(int at) {
        if (isCondition(at) || isJoin(at, on -> true)) return true;
        if (isOneOf(spaced(word(at, "order")), "by") || isOneOf(spaced(word(at, "group")), "by")) return true;
        char count = charAt(Math.max(spaced(word(at, "limit")), spaced(word(at, "offset"))));
        return DriverText.isDigit(count) || count == '$' || count == '?' || count == ':' || count == '@';
    }

    /** {@code , (values (}, as a table. */
    private boolean isValues(int at) {
        int open = charAt(at) == ',' ? gap(at + 1) : -1;
        int end = charAt(open) == '(' ? word(gap(open + 1), "values") : -1;
        return end >= 0 && charAt(gap(end)) == '(';
    }

    /** {@code left join people on}, with {@code after} where it ends. */
    private boolean isJoin(int from, Shape after) {
        int at = from;
        for (int sides = 0; sides <= 3 && at >= 0; sides++) {
            if (isTable(word(at, "join"), table -> isAliased(table, end -> (isOneOf(end, "on") && after.is(end + 2)) || (isOneOf(end, "using") && after.is(end + 5))))) return true;
            int next = -1;
            for (String side : SIDES) next = Math.max(next, spaced(word(at, side)));
            at = next;
        }
        return false;
    }

    /** {@code where} and a comparison, near and on the same line. */
    private boolean isCondition(int where) {
        int from = spaced(word(where, "where"));
        if (from < 0) return false;
        for (int at = from; at <= from + LONG && at < text.length() && text.charAt(at) != '\n'; at++) {
            char c = lower(at);
            if (c == '=' || c == '<' || c == '>') return true;
            if ((c == 'i' || c == 'l' || c == 'b') && !isWordChar(text.charAt(at - 1)) && isOperator(at)) return true;
        }
        return false;
    }

    private boolean isOperator(int at) {
        int in = word(at, "in");
        if (in >= 0 && charAt(gap(in)) == '(') return true;
        int is = spaced(word(at, "is"));
        return isOneOf(at, "like", "ilike", "between") || isOneOf(is, "null") || isOneOf(spaced(word(is, "not")), "null");
    }
}
