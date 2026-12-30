package sh.fita.android;

import java.util.Arrays;

/**
 * What an ORM writes before the query it logs ({@code User Load (0.5ms)  }, {@code [0.5ms] [rows:1] }), from left to
 * right. Each one is looked for by a piece it always has, and once.
 */
final class QueryLeads {
    enum Kind {
        /** Before a query, and nothing else. */
        CERTAIN,
        /** Sequelize, which writes the parameters after the query with nothing around them: {@code …; "ana", 41}. */
        SEQUELIZE,
        /** SQLite did not understand the statement, which comes in the next line, or in GRDB's error between backticks. */
        SQLITE,
        /** Django: {@code (0.001) SELECT …; args=('ana',); alias=default}. */
        DJANGO,
        /** What an app may write too: only before a statement. */
        MAYBE,
        /** SQLAlchemy's parameters, in a log of their own: {@code [generated in 0.00012s] ('ana', 41)}. */
        PARAMETERS,
    }

    /** A place from the one of the mark, or -1 when what is there is something else. */
    private interface Place {
        int of(String text, int mark);
    }

    private static final class Lead {
        final Kind kind;
        final String mark;
        final Place start;
        final Place end;

        Lead(Kind kind, String mark, Place start, Place end) {
            this.kind = kind;
            this.mark = mark;
            this.start = start;
            this.end = end;
        }

        Lead(Kind kind, String mark, Place end) {
            this(kind, mark, (text, at) -> at, end);
        }
    }

    // how far the query is from the start of Ecto's line, and the time it took
    private static final int ECTO = 500;
    private static final int ECTO_TIME = 300;
    private static final String[] ECTO_QUERIES = {"select", "insert", "update", "delete", "with"};
    private static final String[] QUERIES = {": ", " failed: ", " is slow: "};
    // SQLAlchemy's, besides its dialect
    private static final String[] ENGINE = {"generated in", "cached since", "insertmanyvalues", "no key", "caching disabled", "raw sql"};
    private static final String DIALECT = "dialect ";
    private static final String NOT_CACHED = " does not support caching";
    private static final int DIALECT_NAME = 100;
    private static final int TIMING = 200;
    private static final String[] MISSING = {"function: ", "table: ", "column: ", "module: "};
    private static final int MISSING_NAME = 300;
    private static final String UID = "__knexQueryUid";

    private static final Lead[] LEADS = {
        new Lead(Kind.CERTAIN, "QUERY ", QueryLeads::ectoEnd),
        // GORM
        new Lead(Kind.CERTAIN, "ms] [rows:", (text, at) -> timed(text, at, '['), QueryLeads::rowsEnd),
        // Prisma, and TypeORM's debug
        new Lead(Kind.CERTAIN, "prisma:query ", (text, at) -> at + 13),
        new Lead(Kind.CERTAIN, "typeorm:query:", (text, at) -> anyEnd(text, at + 14, "log ", "error ", "slow ")),
        // EF Core
        new Lead(Kind.CERTAIN, "CommandTimeout='", QueryLeads::timeoutEnd),
        // knex's debug
        new Lead(Kind.CERTAIN, UID, QueryLeads::knexEnd),
        new Lead(Kind.SEQUELIZE, "Execut", QueryLeads::sequelizeEnd),
        new Lead(Kind.SQLITE, "\": syntax error", (text, at) -> breakEnd(text, at + 15)),
        new Lead(Kind.SQLITE, "while executing `", QueryLeads::wordStart, (text, at) -> at + 17),
        new Lead(Kind.DJANGO, ") ", QueryLeads::djangoStart, (text, at) -> at + 2),
        // Rails
        new Lead(Kind.MAYBE, "ms)", (text, at) -> timed(text, at, '('), (text, at) -> blanksEnd(text, at + 3, 1, 4)),
        // TypeORM and Drizzle
        new Lead(Kind.MAYBE, "uery", QueryLeads::queryStart, (text, at) -> anyEnd(text, at + 4, QUERIES)),
        // SQLite, with the statement in the next line
        new Lead(Kind.MAYBE, "no such ", QueryLeads::wordStart, QueryLeads::missingEnd),
        // Hibernate, and its version 5
        new Lead(Kind.MAYBE, "Hibernate: ", (text, at) -> at + 11),
        new Lead(Kind.MAYBE, "[Hibernate] ", (text, at) -> at + 12),
        new Lead(Kind.MAYBE, "Slow query took ", QueryLeads::wordStart, (text, at) -> countEnd(text, at + 16, " milliseconds [")),
        new Lead(Kind.MAYBE, "SlowQuery: ", QueryLeads::wordStart, (text, at) -> countEnd(text, at + 11, " milliseconds. SQL: '")),
        new Lead(Kind.PARAMETERS, "[", QueryLeads::engineEnd),
    };

    private final String text;
    private final int[] starts = new int[LEADS.length];
    private final int[] ends = new int[LEADS.length];
    private int found;

    QueryLeads(String text) {
        this.text = text;
        Arrays.fill(starts, -1);
    }

    /** Finds the next one from {@code from} on. */
    boolean next(int from) {
        found = 0;
        for (int i = 0; i < LEADS.length; i++) {
            if (starts[i] < from) look(i, from);
            if (starts[i] < starts[found]) found = i;
        }
        return starts[found] < text.length();
    }

    private void look(int i, int from) {
        Lead lead = LEADS[i];
        for (int mark = text.indexOf(lead.mark, from); mark >= 0; mark = text.indexOf(lead.mark, mark + 1)) {
            starts[i] = lead.start.of(text, mark);
            ends[i] = lead.end.of(text, mark);
            if (starts[i] >= from && ends[i] >= 0) return;
        }
        starts[i] = text.length();
    }

    int start() {
        return starts[found];
    }

    /** Where the one found ends. */
    int end() {
        return ends[found];
    }

    /** Is GORM's in it, which writes its values between double quotes? */
    boolean isGorm() {
        return kind() == Kind.CERTAIN && text.substring(start(), end()).contains("[rows:");
    }

    Kind kind() {
        return LEADS[found].kind;
    }

    // ----- each one -----

    /** {@code QUERY OK source="users" db=0.5ms idle=12.3ms}, and the query in the next line. */
    private static int ectoEnd(String text, int at) {
        int from = anyEnd(text, at + 6, "OK", "ERROR");
        if (from < 0) return -1;
        int time = from;
        while (!text.startsWith(" db=", time) || !isDigit(text, time + 4)) {
            if (time == text.length() || time == from + ECTO_TIME || text.charAt(time) == '\n') return -1;
            time++;
        }
        for (int i = from; i <= from + ECTO && i < text.length(); i++) {
            if (text.charAt(i) == '\n') return i + 1;
            if (text.startsWith(DriverText.WRITTEN_BREAK, i)) return i + 2;
            if (text.charAt(i) != ' ') continue;
            for (String query : ECTO_QUERIES) {
                int end = i + 1 + query.length();
                if (text.regionMatches(true, i + 1, query, 0, query.length()) && end < text.length() && DriverText.isSpace(text.charAt(end))) return i + 1;
            }
        }
        return -1;
    }

    private static int rowsEnd(String text, int at) {
        int count = at + 10;
        return after(text, digitsEnd(text, text.startsWith("-", count) ? count + 1 : count, 18), "] ");
    }

    private static int timeoutEnd(String text, int at) {
        int end = after(text, digitsEnd(text, at + 16, 9), "']");
        return end < 0 || !isDigit(text, at + 16) ? -1 : blanksEnd(text, end, 0, 4);
    }

    /** {@code __knexQueryUid: 'x1', sql: '}, also inside another JSON. */
    private static int knexEnd(String text, int at) {
        int id = quoteEnd(text, colonEnd(text, at + UID.length()));
        if (id < 0) return -1;
        int end = id;
        while (end < text.length() && end <= id + 50 && (StatementWords.isWordChar(text.charAt(end)) || text.charAt(end) == '-')) end++;
        end = end == id ? -1 : after(text, quoteEnd(text, end), ",");
        if (end < 0) return -1;
        end = blanksEnd(text, end, 0, 20);
        int name = quoteEnd(text, end);
        end = colonEnd(text, after(text, name < 0 ? end : name, "sql"));
        return end < 0 ? -1 : anyEnd(text, end, "'", "\"", "`", "\\'", "\\\"", "\\`");
    }

    /** After the quote that closes a name, if there is one, and the colon. */
    private static int colonEnd(String text, int at) {
        if (at < 0) return -1;
        int quote = quoteEnd(text, at);
        int end = after(text, quote < 0 ? at : quote, ":");
        return end >= 0 && text.startsWith(" ", end) ? end + 1 : end;
    }

    private static int quoteEnd(String text, int at) {
        return at < 0 ? -1 : anyEnd(text, at, "'", "\"", "\\'", "\\\"");
    }

    /** {@code Executing (default): }, or with the id of a transaction. */
    private static int sequelizeEnd(String text, int at) {
        int from = anyEnd(text, at + 6, "ing (", "ed (");
        if (from < 0) return -1;
        int end = after(text, from, "default");
        if (end >= 0) return after(text, end, "): ");
        for (end = from; end < text.length() && end < from + 36; end++) {
            char c = text.charAt(end);
            if (!DriverText.isDigit(c) && (c < 'a' || c > 'f') && c != '-') return -1;
        }
        return after(text, end, "): ");
    }

    private static int djangoStart(String text, int at) {
        int dot = at - 4;
        return dot > 0 && text.charAt(dot) == '.' && digitsBefore(text, at) == dot + 1 ? timed(text, at, '(') : -1;
    }

    private static int queryStart(String text, int at) {
        boolean opens = at > 0 && (text.charAt(at - 1) | 0x20) == 'q' && startsWord(text, at - 1);
        return opens ? at - 1 : -1;
    }

    /** After a number and {@code then}. */
    private static int countEnd(String text, int at, String then) {
        int end = digitsEnd(text, at, 18);
        return end == at ? -1 : after(text, end, then);
    }

    /** {@code no such function: f}, and the line break. */
    private static int missingEnd(String text, int at) {
        int name = anyEnd(text, at + 8, MISSING);
        if (name < 0) return -1;
        int end = name;
        while (end < text.length() && end < name + MISSING_NAME && text.charAt(end) != '\n' && text.charAt(end) != '\\') end++;
        return end == name ? -1 : breakEnd(text, end);
    }

    /** Where the parameters open. */
    private static int engineEnd(String text, int at) {
        int end = anyEnd(text, at + 1, ENGINE);
        if (text.startsWith(DIALECT, at + 1)) {
            int from = at + 1 + DIALECT.length();
            int name = from;
            while (name < text.length() && name < from + DIALECT_NAME && !DriverText.isSpace(text.charAt(name))) name++;
            end = name == from ? -1 : after(text, name, NOT_CACHED);
        }
        if (end < 0) return -1;
        if (text.startsWith(" ", end)) {
            int from = end + 1;
            end = from;
            while (end < text.length() && end < from + TIMING && text.charAt(end) != ']' && text.charAt(end) != '\n') end++;
            if (end == from) return -1;
        }
        end = after(text, end, "] ");
        return end >= 0 && end < text.length() && "[({".indexOf(text.charAt(end)) >= 0 ? end : -1;
    }

    /** After a line break, real or written out. */
    private static int breakEnd(String text, int at) {
        return anyEnd(text, at, "\n", DriverText.WRITTEN_BREAK);
    }

    // ----- the pieces -----

    /** Where {@code open} is, right before the time that ends at {@code end}: {@code (0.5}, {@code [12}. */
    private static int timed(String text, int end, char open) {
        int at = digitsBefore(text, end);
        if (at == end) return -1;
        if (at > 0 && text.charAt(at - 1) == '.') {
            int whole = digitsBefore(text, at - 1);
            if (whole == at - 1) return -1;
            at = whole;
        }
        return at > 0 && text.charAt(at - 1) == open ? at - 1 : -1;
    }

    private static int digitsBefore(String text, int end) {
        int at = end;
        while (at > 0 && at > end - 9 && DriverText.isDigit(text.charAt(at - 1))) at--;
        return at;
    }

    private static int digitsEnd(String text, int from, int max) {
        int end = from;
        while (end < from + max && isDigit(text, end)) end++;
        return end;
    }

    private static boolean isDigit(String text, int at) {
        return at < text.length() && DriverText.isDigit(text.charAt(at));
    }

    private static int wordStart(String text, int at) {
        return startsWord(text, at) ? at : -1;
    }

    private static boolean startsWord(String text, int at) {
        return at == 0 || !StatementWords.isWordChar(text.charAt(at - 1));
    }

    /** After the spaces at {@code from}, up to {@code max}, or -1 with less than {@code min}. */
    private static int blanksEnd(String text, int from, int min, int max) {
        int end = from;
        while (end < text.length() && end < from + max && DriverText.isSpace(text.charAt(end))) end++;
        return end < from + min ? -1 : end;
    }

    private static int after(String text, int at, String mark) {
        return at >= 0 && text.startsWith(mark, at) ? at + mark.length() : -1;
    }

    private static int anyEnd(String text, int at, String... marks) {
        for (String mark : marks) if (text.startsWith(mark, at)) return at + mark.length();
        return -1;
    }
}
