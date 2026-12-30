package sh.fita.android;

/**
 * Where the queries of a log start, by what the ORM writes before them ({@link QueryLeads}). What an app may write too is
 * only one of those before a query.
 */
final class QueryStarts {
    private static final String[] VERBS = {
        "select", "insert", "replace", "merge", "update", "delete", "with", "call", "do", "create", "alter", "drop", "set",
        "show", "explain", "pragma", "truncate", "values", "exec", "execute", "begin",
    };
    private static final int BLANKS = 20;

    private final String text;
    private final boolean isQuery;
    private final StatementStart start;
    private final DriverText.Seeker s;
    private final QueryLeads leads;
    private int index = -1;

    QueryStarts(String text, boolean isQuery) {
        this.text = text;
        this.isQuery = isQuery;
        start = new StatementStart(text);
        s = new DriverText.Seeker(text);
        leads = new QueryLeads(text);
    }

    /** Where what comes before the next query starts, from {@code from} on, or the end of the text. It only goes forward. */
    int next(int from) {
        if (index >= from) return index;
        index = text.length();
        // one that is not may have another in it
        for (int at = from; index == text.length() && leads.next(at); at = leads.start() + 1) if (isOne()) index = leads.start();
        return index;
    }

    /** Where what comes before the one {@link #next} found ends. */
    int end() {
        return leads.end();
    }

    QueryLeads.Kind kind() {
        return leads.kind();
    }

    boolean isGorm() {
        return leads.isGorm();
    }

    private boolean isOne() {
        QueryLeads.Kind kind = leads.kind();
        if (kind == QueryLeads.Kind.PARAMETERS) return true;
        if (WholeStatement.isRepeated(text, leads.end())) return false;
        if (kind == QueryLeads.Kind.CERTAIN) return true;
        int from = pastComments(leads.end());
        if (start.is(from, text.length()) || MisspeltVerb.is(text, from)) return true;
        boolean django = kind == QueryLeads.Kind.DJANGO;
        if (django && s.seek(QueryLog.ALIAS, from) < text.length()) return true;
        boolean enough = isQuery || kind == QueryLeads.Kind.SEQUELIZE || kind == QueryLeads.Kind.SQLITE
                || (django && s.seek(QueryLog.ARGS, from) < text.length());
        return enough && isVerb(from);
    }

    /** Does the text start with a query, when its logger only writes them? */
    boolean isAtStart() {
        int from = pastComments(0);
        return isVerb(from) || MisspeltVerb.is(text, from);
    }

    /** Is the text a statement, after its comments? {@code misspelt} is when something else says that it is one. */
    static boolean isStatement(String text, boolean misspelt) {
        QueryStarts starts = new QueryStarts(text, false);
        int from = starts.pastComments(0);
        return starts.start.is(from, text.length()) || (misspelt && MisspeltVerb.is(text, from));
    }

    /** Any of the words a query starts with, for a log that is known to be of one. */
    private boolean isVerb(int from) {
        int at = from;
        while (at < text.length() && DriverText.isSpace(text.charAt(at))) at++;
        return start.isOneOf(at, VERBS);
    }

    /** After the comments at {@code from}: Rails and sqlcommenter write some before the statement. */
    private int pastComments(int from) {
        int at = from;
        for (int open = blanksEnd(at); text.startsWith("/*", open); open = blanksEnd(at)) {
            int end = s.seek("*/", open + 2);
            if (end == text.length()) break;
            at = end + 2;
        }
        return at;
    }

    private int blanksEnd(int from) {
        int at = from;
        while (at < text.length() && at < from + BLANKS && DriverText.isSpace(text.charAt(at))) at++;
        return at;
    }
}
