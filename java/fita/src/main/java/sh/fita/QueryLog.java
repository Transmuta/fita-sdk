package sh.fita;

import java.util.Arrays;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * The queries an ORM logs, without the values in them ({@code contract/driver_text.json}, {@code query_logs}): the query
 * stays, and its parameters, written after it, go, with the values the app wrote by hand.
 *
 * <p>What says that a text is one of them is its shape: what the ORM writes before the query, or a whole statement at the
 * beginning of the text or of a line. {@code User Load balancer (2ms)} and {@code args=(1, 2)} are the app's own words.
 */
final class QueryLog {
    private static final String SPACES = StatementStart.SPACES;
    private static final String GAP = StatementStart.GAP;
    private static final String UPDATE_WORDS = StatementStart.UPDATE_WORDS;
    private static final String DELETE_WORDS = StatementStart.DELETE_WORDS;
    private static final String REPLACE_WORDS = StatementStart.REPLACE_WORDS;
    private static final String MAYBE = StatementStart.MAYBE;
    private static final String TABLE = StatementStart.TABLE;
    private static final String ALIAS = StatementStart.ALIAS;
    // the edges of a word, which Java's \b has for the letters of any language, in some versions
    private static final String WORD_START = "(?<![A-Za-z0-9_])";
    private static final String WORD_END = StatementStart.WORD_END;

    private static final Pattern HAS_COLOR = Pattern.compile("\\[[0-9;]{0,20}m");
    // the colours of a terminal, also written out: Rails, GORM and TypeORM put them in the middle of the query
    private static final Pattern COLOR = Pattern.compile("(?:\\x1b|\\\\(?i:u001b|x1b|e)|\\\\033)\\[[0-9;]{0,20}[mM]");

    // What comes before a query, and nothing else: Ecto's (QUERY OK source="users" db=0.5ms, and the query in the next
    // line), GORM's, Prisma's, TypeORM's debug, EF Core's and knex's debug
    private static final String CERTAIN = "QUERY (?:OK|ERROR)(?=[^\\n]{0,300} db=[0-9])[^\\n]{0,500}?(?:\\n|\\\\n| (?=(?i:select|insert|update|delete|with)[" + SPACES + "]))"
            + "|\\[[0-9]{1,9}(?:\\.[0-9]{1,9})?ms\\] \\[rows:-?[0-9]{0,18}\\] "
            + "|prisma:query "
            + "|typeorm:query:(?:log|error|slow) "
            + "|CommandTimeout='[0-9]{1,9}'\\][" + SPACES + "]{0,4}"
            + "|__knexQueryUid\\\\?[\"']?: ?\\\\?[\"'][A-Za-z0-9_-]{1,50}\\\\?[\"'],[" + SPACES + "]{0,20}\\\\?[\"']?sql\\\\?[\"']?: ?\\\\?[\"'`]";
    // Sequelize, which writes the parameters after the query with nothing around them: …; "ana", 41
    private static final String SEQUELIZE = "Execut(?:ing|ed) \\((?:default|[0-9a-f-]{36})\\): ";
    // SQLite did not understand the statement, which comes in the next line, or in GRDB's error between backticks
    private static final String SQLITE = "\": syntax error(?:\\n|\\\\n)|" + WORD_START + "while executing `";
    // Django: (0.001) SELECT …; args=('ana',); alias=default
    private static final String DJANGO = "\\([0-9]{1,9}\\.[0-9]{3}\\) ";
    // What an app may write too, only before a statement: Rails (User Load (0.5ms)  SELECT …), TypeORM and Drizzle, SQLite
    // with the statement in the next line, and Hibernate
    private static final String MAYBE_QUERY = "\\([0-9]{1,9}(?:\\.[0-9]{1,9})?ms\\)[" + SPACES + "]{1,4}"
            + "|" + WORD_START + "[Qq]uery(?: failed| is slow)?: "
            + "|" + WORD_START + "no such (?:function|table|column|module): [^\\n\\\\]{1,300}(?:\\n|\\\\n)"
            + "|Hibernate: "
            + "|\\[Hibernate\\] "
            + "|" + WORD_START + "Slow query took [0-9]{1,18} milliseconds \\["
            + "|" + WORD_START + "SlowQuery: [0-9]{1,18} milliseconds\\. SQL: '(?:prep[0-9]{1,9}: )?";
    // Hibernate's others, beyond the contract, before a statement or its HQL
    private static final String HIBERNATE = "(?:" + WORD_START + "(?:HQL ?: |Find: |SQL: '|generating \\(|statement \\[|ResultSet ?: )|Interpretation\\( `|QueryParameters\\(|InterpretationImpl \\()"
            + "(?:prep[0-9]{1,9}: )?";
    private static final Pattern LEAD = Pattern.compile("(" + CERTAIN + ")|(" + SEQUELIZE + ")|(" + SQLITE + ")|(" + DJANGO + ")|" + MAYBE_QUERY + "|(" + HIBERNATE + ")");
    // any of the words a query starts with, for a log that is known to be of one
    private static final Pattern VERB = Pattern.compile("[" + SPACES + "]*+(?i:select|insert|replace|merge|update|delete|with|call|do|create|alter|drop|set|show|explain"
            + "|pragma|truncate|values|exec|execute|begin)" + WORD_END);

    // where the query was called from, in the next line (↳ app/models/user.rb:12), and the stack; or how long it took, in
    // Hibernate's statistics
    private static final Pattern CALLER = Pattern.compile("(?:\\n|\\\\n)(?:[" + SPACES + "]{0,20}\u21b3|[" + SPACES + "]{1,20}at )|, time: [0-9]{1,18}ms, rows: [0-9]");
    // Sequelize's parameters, and Django's
    private static final Pattern AFTER_QUERY = Pattern.compile("; (?=\\\\*\"|[0-9{\\[-]|(?:null|true|false)" + WORD_END + ")");
    private static final Pattern ARGS = Pattern.compile("; args=(?=[\\[({])");
    // SQLAlchemy's, in a log of their own: [generated in 0.00012s] ('ana', 41)
    private static final Pattern ENGINE = Pattern.compile("\\[(?:generated in|cached since|insertmanyvalues|no key|caching disabled|raw sql|dialect [^" + SPACES
            + "]{1,100} does not support caching)(?: [^\\]\\n]{1,200})?\\] (?=[\\[({])");
    // the same with the logger's name to say it: an older SQLAlchemy's parameters, and the rows it read
    private static final Pattern ROW = Pattern.compile("[" + SPACES + "]*+(?:Row )?(?=[\\[({])");
    // only that, from the start to the end: [app] (0.001) SELECT … is not
    private static final Pattern WHOLE_ROW = Pattern.compile("([" + SPACES + "]*+(?:Row )?)[\\[({][" + SPACES + "]*+(?:[\"'0-9\\[({<-]|[A-Za-z0-9_]++\\(|None|True|False|nil|null|true|false)");

    private static final String CONDITION = "(?i:where)" + GAP + "[^\\n]{0,300}?(?:[=<>]|" + WORD_START + "(?:(?i:in)" + MAYBE + "\\(|(?i:i?like|between)" + WORD_END
            + "|(?i:is)" + GAP + "(?:(?i:not)" + GAP + ")?(?i:null)" + WORD_END + "))";
    // left join b on
    private static final String JOINED = "(?:(?i:left|right|full|inner|outer|cross|natural)" + GAP + "){0,3}(?i:join)" + GAP + TABLE + ALIAS + GAP
            + "(?i:on|using)" + WORD_END;
    // what follows the table of a select, in a statement and not in a sentence ("select a plan from the list")
    private static final Pattern AFTER_TABLE = Pattern.compile(GAP + "(?i:from)" + GAP + TABLE + ALIAS + "(?:," + MAYBE + "\\(" + MAYBE + "(?i:values)" + MAYBE + "\\(|" + GAP + "(?:" + CONDITION
            + "|" + JOINED
            + "|(?i:order|group)" + GAP + "(?i:by)" + WORD_END
            + "|(?i:limit|offset)" + GAP + "[0-9$?:@]))");
    // the other statements, when nothing else says that the text is one
    private static final Pattern WHOLE = Pattern.compile("(?:(?i:insert)(?:" + GAP + "[A-Za-z0-9_]{1,20}){0,3}|" + REPLACE_WORDS + ")" + GAP + "(?i:into)" + GAP + TABLE
            + "(?:" + GAP + "(?i:as)" + GAP + "[A-Za-z0-9_\"]{1,60})?" + MAYBE
            + "(?:\\([^()]{1,2000}\\)" + MAYBE + ")?(?i:values|select|default|overriding|set)" + WORD_END
            + "|" + UPDATE_WORDS + TABLE + ALIAS + "(?:" + GAP + JOINED + "[^\\n]{1,300}?)?" + GAP + "(?i:set)" + GAP + "[^" + SPACES + "=]{1,300}" + MAYBE + "="
            + "|" + DELETE_WORDS + TABLE + ALIAS + GAP + "(?:" + CONDITION + "|(?i:using)" + WORD_END + ")"
            + "|(?i:merge)" + GAP + "(?i:into)" + GAP + TABLE + ALIAS + GAP + "(?i:using)(?:" + MAYBE + "\\(" + MAYBE + "(?i:select|values|with)" + WORD_END
            + "|" + GAP + TABLE + ALIAS + GAP + "(?i:on)" + WORD_END + "[^\\n]{1,300}?=)"
            + "|(?i:with)" + GAP + "(?:(?i:recursive)" + GAP + ")?" + TABLE + MAYBE + "(?:\\([^()]{1,1000}\\)" + MAYBE + ")?(?i:as)" + MAYBE
            + "(?:(?:(?i:not)" + GAP + ")?(?i:materialized)" + MAYBE + ")?\\(" + MAYBE + "(?i:select|insert|update|delete|values)" + WORD_END
            + "|" + StatementStart.DO);
    // the database's name, which ends the line in the newer ones, and may be written in a value of the older ones
    private static final Pattern ALIAS_END = Pattern.compile("; alias=[^" + SPACES + "'\"()\\[\\]{},;]+[" + SPACES + "]*+");
    private static final Pattern FROM = Pattern.compile(GAP + "(?i:from)" + GAP);
    // what may be before a whole statement: the beginning, a line, or what a logger writes (DEBUG: , [db] )
    private static final Pattern BEFORE = Pattern.compile("(?:^|\\n|\\\\n|[:\\])>|]|\\*/)[" + SPACES + "]{0,4}\\z");
    // the same, and what a program writes between two errors, or before one that is in a list, an object or brackets
    private static final Pattern JOINED_BY = Pattern.compile("(?:^|\\n|\\\\n|[:\\])>|;,(\\[\"'`]|\\*/|[" + SPACES + "]-|(?i:caused by))[" + SPACES + "]{0,4}\\z");
    // a library's error, whose statement ends where it says
    private static final String[] REPEATED = {"[SQL: ", "### SQL: ", "Failed query: "};

    // " - " and what a driver says, and not the rest of a subtraction (a - b and)
    private static final Pattern BY_DASH = Pattern.compile(" - (?![A-Za-z0-9_.\"$?:]+[" + SPACES + "]*(?:\\z|[,)=<>;+*/|-]|(?i:and|or|from|as|then|where|order|group|limit)"
            + WORD_END + "))(?=[A-Za-z])");

    // beyond the contract, Hibernate's statement, which goes up to the bracket of the error
    private static final String OF_HIBERNATE = "executing SQL [";

    /** What comes after a query: its parameters, or, with nothing before it but the logger's word, the driver's error. */
    private enum After { NOTHING, VALUES, ARGS, ERROR }

    private final String text;
    private final int length;
    private final StatementValues values;
    private final StatementStart statements;
    private final DriverText.Seeker seek;
    private final Matcher verb;
    private final StatementStart.Next caller;
    private final StatementStart.Next sequelize;
    private final StatementStart.Next django;
    private final StatementStart.Next dash;
    private final StatementStart.Next said;
    private final StatementStart.Next table;
    private final StatementText.AfterSentence sentence;
    // is it GORM's, which writes its values between double quotes?
    private final boolean gorm;
    private final Leads leads;
    private boolean found;

    private QueryLog(String text, DriverText.Known known, boolean mysql, StatementText.Sentences sentences) {
        this.text = text;
        length = text.length();
        values = new StatementValues(text, mysql);
        statements = new StatementStart(text);
        seek = new DriverText.Seeker(text);
        verb = VERB.matcher(text);
        caller = new StatementStart.Next(CALLER, text);
        sequelize = new StatementStart.Next(AFTER_QUERY, text);
        django = new StatementStart.Next(ARGS, text);
        dash = new StatementStart.Next(BY_DASH, text);
        said = new StatementStart.Next(StatementText.SAID, text);
        table = new StatementStart.Next(FROM, text);
        sentence = sentences == null ? (from, to) -> false : sentences.in(text);
        gorm = known.gorm;
        leads = new Leads(known.query);
    }

    /**
     * The log of a query without its values. {@code known.query}: the logger's name says it is one. With {@code sentences},
     * it stops at the first query that comes after one.
     */
    static String hide(String text, DriverText.Known known, boolean mysql, StatementText.Sentences sentences) {
        return hide(text, known, mysql, sentences, false);
    }

    /** Only the queries, and the parameters, that something before them says are a log's. */
    static String hideAfterLeads(String text, DriverText.Known known, boolean mysql) {
        return hide(text, known, mysql, null, true);
    }

    private static String hide(String text, DriverText.Known known, boolean mysql, StatementText.Sentences sentences, boolean onlyLeads) {
        if (!known.query && !mayBe(text)) return text;
        // the colours leave only once the text is known to be a query's
        String plain = text.indexOf('[') >= 0 && HAS_COLOR.matcher(text).find() ? withoutColors(text) : text;
        QueryLog log = new QueryLog(plain, known, mysql, sentences);
        log.read(known.query, onlyLeads);
        String out = log.values.end();
        return log.found || (known.query && !out.equals(plain)) ? out : text;
    }

    /**
     * The values of every whole statement of the text, and not only of the first one: errors come one inside another, and a
     * log may have many. Each ends where the driver says something, at the start of a log, or at the quote it is between.
     * {@code joined}: the text has something of a database's already. Only then does a {@code " - "} or a {@code "; "} start
     * another one, as in an app's own {@code job 7 - insert …} it does not.
     */
    static String hideEachStatement(String text, DriverText.Known known, boolean mysql, boolean joined) {
        if (!mayBe(text)) return text;
        QueryLog log = new QueryLog(text, new DriverText.Known(known.mysql, false, known.gorm), mysql, null);
        log.eachStatement(joined ? JOINED_BY : BEFORE);
        return log.values.end();
    }

    private void eachStatement(Pattern before) {
        StatementStart.Next code = new StatementStart.Next(StatementText.CODE_OF_H2, text);
        for (int at = wholeStatement(0, before); at < length; ) {
            int quote = closingQuote(at);
            boolean hibernate = text.startsWith(OF_HIBERNATE, at - OF_HIBERNATE.length());
            boolean h2 = StatementText.isOfH2(text, at);
            int end = at;
            int to;
            do {
                Lead lead = leads.from(end);
                to = Math.min(Math.min(quote, lead == null ? length : lead.index), Math.min(caller.from(end), Math.min(dash.from(end), said.from(end))));
                if (h2) to = Math.min(to, code.from(end));
                if (hibernate) to = Math.min(to, seek.seek("] [", end));
                if (to < end) break;
                end = values.hideLogged(end, to, at, gorm);
            } while (end > to);
            at = wholeStatement(Math.max(to, at + 1), before);
        }
    }

    /** Where the quote right before {@code at} closes, before its backslashes, or the end of the text without one. */
    private int closingQuote(int at) {
        if (at == 0 || "\"'`".indexOf(text.charAt(at - 1)) < 0) return length;
        int mark = at - 1;
        while (mark > Math.max(0, at - 12) && text.charAt(mark - 1) == '\\') mark--;
        int past = ObjectText.closingQuote(text, mark, at - 1);
        return past < 0 ? length : past - (at - mark);
    }

    /** Where a log of a query starts: at what the ORM writes before the query, or before its parameters (SQLAlchemy). */
    private static final class Lead {
        final int index;
        final int end;
        final After after;
        final boolean engine;
        /** GORM's own, which says that it is. */
        final boolean gorm;
        /** One of the JVM's, which the contract does not have. */
        final boolean beyond;

        Lead(int index, int end, After after, boolean engine, boolean gorm, boolean beyond) {
            this.index = index;
            this.end = end;
            this.after = after;
            this.engine = engine;
            this.gorm = gorm;
            this.beyond = beyond;
        }
    }

    /**
     * The leads of the text, looked for only going forward. One with no query after it, where an app may write it, is not
     * one.
     */
    private final class Leads {
        private final boolean known;
        private final Matcher queries = LEAD.matcher(text);
        private final Matcher engines = ENGINE.matcher(text);
        private Lead query = new Lead(-1, 0, After.NOTHING, false, false, false);
        private Lead engine = query;

        Leads(boolean known) {
            this.known = known;
        }

        /** The first one from {@code at} on, or {@code null}. */
        Lead from(int at) {
            if (query != null && query.index < at) query = nextQuery(at);
            if (engine != null && engine.index < at) {
                engine = at <= length && engines.find(at) ? new Lead(engines.start(), engines.end(), After.NOTHING, true, false, false) : null;
            }
            return query == null || (engine != null && engine.index < query.index) ? engine : query;
        }

        /** Where the first one of the contract is, or the end of the text. */
        int first() {
            Lead lead = from(0);
            while (lead != null && lead.beyond) lead = from(lead.end);
            return lead == null ? length : lead.index;
        }

        private Lead nextQuery(int at) {
            for (int from = at; from <= length && queries.find(from); from = queries.end()) {
                if (!startsQuery(queries.end())) continue;
                After after = queries.start(2) >= 0 ? After.VALUES : queries.start(4) >= 0 ? After.ARGS : After.NOTHING;
                boolean isGorm = queries.start(1) >= 0 && text.substring(queries.start(), queries.end()).contains("[rows:");
                return new Lead(queries.start(), queries.end(), after, false, isGorm, queries.start(5) >= 0);
            }
            return null;
        }

        private boolean startsQuery(int end) {
            if (isRepeated(end)) return false;
            if (queries.start(1) >= 0) return true;
            int start = pastComments(end);
            boolean django = queries.start(4) >= 0;
            return statements.isAt(start) || statements.isHql(start) || isMisspelt(start) || (django && seek.seek("; alias=", start) < length)
                    || ((known || queries.start(2) >= 0 || queries.start(3) >= 0 || (django && seek.seek("; args=", start) < length)) && isVerb(start));
        }
    }

    private void read(boolean isQuery, boolean onlyLeads) {
        // what comes first is what the text is: a lead further on may be in a value, which anybody writes
        Lead lead = leads.from(0);
        int first = lead == null ? length : lead.index;
        int at = 0;
        int start = isQuery && !onlyLeads ? pastComments(0) : 0;
        if (onlyLeads) at = 0;
        else if (isQuery && first > 0 && (isVerb(start) || isMisspelt(start))) at = query(0, After.NOTHING, gorm, true);
        else {
            int whole = wholeStatement(0, BEFORE);
            if (whole < first && !sentence.test(0, whole)) at = query(whole, After.ERROR, gorm, true);
        }
        for (lead = leads.from(at); lead != null; lead = leads.from(at)) {
            if (sentence.test(at, lead.index)) return;
            if (lead.engine) {
                found = true;
                at = lastCloser(text, lead.end, DriverText.lineEnd(text, lead.end));
                values.cover(lead.end + 1, at);
            } else at = query(lead.end, lead.after, gorm || lead.gorm, false);
        }
    }

    /** A text that is only a row, or the parameters alone: {@code ('ana', 41)}. {@code null}, when it is not. */
    static String hideRow(String text) {
        return hideBrackets(text, true);
    }

    /**
     * What the text of a query's logger has between the brackets it starts with: {@code [db] select …}. It goes after
     * everything else, or a statement and a driver's sentence that come later in the text would lose what says what they
     * are.
     */
    static String hideOpening(String text) {
        String out = hideBrackets(text, false);
        return out == null ? text : out;
    }

    /** Without what is in the brackets that open the text, when no lead comes before them, or {@code null}. */
    private static String hideBrackets(String text, boolean isWhole) {
        String shown = withoutHidden(text);
        int row = rowAt(shown);
        if (row < 0 || (isWhole && !isWholeRow(shown))) return null;
        if (new QueryLog(text, new DriverText.Known(false, true), false, null).leads.first() < (isWhole ? row + 1 : text.length())) return null;
        return text.substring(0, row + 1) + Redact.REDACTED + text.substring(lastCloser(shown, row, text.length()));
    }

    /** The same length, without the brackets of what is already hidden, which open and close nothing. */
    private static String withoutHidden(String text) {
        return text.replace(Redact.REDACTED, "x".repeat(Redact.REDACTED.length()));
    }

    /** Where the bracket a text starts with is, or -1. */
    private static int rowAt(String text) {
        Matcher m = ROW.matcher(text);
        return m.lookingAt() ? m.end() : -1;
    }

    private static boolean isWholeRow(String text) {
        Matcher m = WHOLE_ROW.matcher(text);
        int end = text.length();
        while (end > 0 && DriverText.isSpace(text.charAt(end - 1))) end--;
        return m.lookingAt() && m.end() < end && text.charAt(end - 1) == closerOf(text.charAt(m.end(1)));
    }

    /**
     * {@code selct 'ana'}: a database repeats it, and the ORM logs it. Only where something else says that it is a query.
     */
    private boolean isMisspelt(int at) {
        int from = at;
        while (from < length && from < at + 20 && DriverText.isSpace(text.charAt(from))) from++;
        int to = from;
        while (to < length && to < from + 8 && DriverText.isLetter(text.charAt(to))) to++;
        if (to - from < 5 || to - from > 7 || to == length || !DriverText.isSpace(text.charAt(to))) return false;
        String word = text.substring(from, to).toLowerCase(Locale.ROOT);
        if (NOT_MISSPELT.contains(word) || word.indexOf('_') >= 0) return false;
        for (String verb : MISSPELT) {
            if (isNear(word, verb)) return !word.startsWith(verb) || "sdr".indexOf(word.charAt(verb.length())) < 0;
        }
        return false;
    }

    private static final List<String> MISSPELT = List.of("select", "insert", "update", "delete");
    // one letter away from them too, and words of an app: elect, invert 5 images; as are selects, updated and deleter
    private static final Set<String> NOT_MISSPELT = Set.of("elect", "invert", "inset");

    /** Is {@code word} the other with one letter missing, added or changed, or with two neighbours swapped? */
    private static boolean isNear(String word, String other) {
        int more = word.length() - other.length();
        if (word.equals(other) || Math.abs(more) > 1) return false;
        int i = 0;
        while (i < word.length() && i < other.length() && word.charAt(i) == other.charAt(i)) i++;
        if (more < 0) return word.substring(i).equals(other.substring(i + 1));
        if (more > 0) return word.substring(i + 1).equals(other.substring(i));
        if (word.substring(i + 1).equals(other.substring(i + 1))) return true;
        return i + 1 < word.length() && word.charAt(i) == other.charAt(i + 1) && word.charAt(i + 1) == other.charAt(i)
                && word.substring(i + 2).equals(other.substring(i + 2));
    }

    private boolean isVerb(int at) {
        return verb.region(at, length).lookingAt();
    }

    /**
     * Hides the values of the query that starts at {@code from}, up to where it was called from, and the parameters after
     * it, and says where it ends. What looks like any of them inside a value is not one. {@code texts}: what is between
     * double quotes is a text. {@code isFirst}: it is before any lead, and ends at the next one.
     */
    private int query(int from, After after, boolean texts, boolean isFirst) {
        found = true;
        for (int at = from; ; ) {
            int to = caller.from(at);
            Lead next = isFirst ? leads.from(at) : null;
            if (next != null && next.index > 0) to = Math.min(to, next.index);
            int opens = after == After.VALUES ? sequelize.from(at) : after == After.ARGS ? django.from(at) : length;
            if (after == After.ERROR) to = Math.min(to, Math.min(dash.from(at), said.from(at)));
            to = Math.min(to, opens);
            at = values.hideLogged(at, to, from, texts);
            if (at > to) continue;
            if (to == length || to != opens) return to;
            if (after == After.VALUES) {
                values.cover(opens + "; ".length(), length);
                return length;
            }
            int open = opens + "; args=".length();
            int end = DriverText.lineEnd(text, open);
            int alias = lastIn(text, "; alias=", open, end);
            boolean isAlias = alias > open && ALIAS_END.matcher(text).region(alias, end).matches();
            values.cover(open + 1, lastCloser(text, open, isAlias ? alias : end));
            return end;
        }
    }

    /** What closes the group that opens at {@code open}: the last one before {@code to}, since a value has them too. */
    private static int lastCloser(String text, int open, int to) {
        int at = lastIn(text, String.valueOf(closerOf(text.charAt(open))), open + 1, to);
        return at < 0 ? to : at;
    }

    private static char closerOf(char open) {
        return open == '[' ? ']' : open == '(' ? ')' : '}';
    }

    private static int lastIn(String text, String mark, int from, int to) {
        for (int i = to - mark.length(); i >= from; i--) if (text.startsWith(mark, i)) return i;
        return -1;
    }

    /** What comes after the comments at {@code from}: Rails and sqlcommenter write some before the statement. */
    private int pastComments(int from) {
        int at = from;
        while (true) {
            int open = at;
            while (open < length && open < at + 20 && DriverText.isSpace(text.charAt(open))) open++;
            if (!text.startsWith("/*", open)) return at;
            int end = seek.seek("*/", open + 2);
            if (end == length) return at;
            at = end + 2;
        }
    }

    private boolean isRepeated(int at) {
        for (String mark : REPEATED) if (text.startsWith(mark, at - mark.length())) return true;
        return false;
    }

    /** The start of a whole statement from {@code at} on, with nothing before it that says so, or the end of the text. */
    private int wholeStatement(int at, Pattern before) {
        Matcher words = StatementText.FIRST_WORD.matcher(text);
        Matcher whole = WHOLE.matcher(text);
        Matcher afterTable = AFTER_TABLE.matcher(text);
        for (int i = StatementStart.find(words, at, length); i < length; i = StatementStart.find(words, i + 1, length)) {
            if (isRepeated(i) || !before.matcher(text.substring(Math.max(0, i - 14), i)).find()) continue;
            if (whole.region(i, length).lookingAt()) return i;
            if (text.regionMatches(true, i, "select", 0, 6) && afterTable.region(table.from(i), length).lookingAt()) return i;
        }
        return length;
    }

    // the words of a statement, and what an ORM writes around one
    private static final String[] WORDS = {
        "select", "insert", "update", "delete", "replace", "merge", "with ", "cast(", "call ", "do ", "create ", "alter ", "] [", "] (", "] {", "[rows:", "execut",
        "args=", "where ", "query", "hibernate", "ms)", "syntax error",
    };
    private static final int[][] BY_FIRST = byFirst();

    private static int[][] byFirst() {
        int[][] out = new int[128][];
        for (int i = 0; i < WORDS.length; i++) {
            for (char c : new char[] {WORDS[i].charAt(0), Character.toUpperCase(WORDS[i].charAt(0))}) {
                int[] known = out[c] == null ? new int[0] : out[c];
                if (known.length > 0 && known[known.length - 1] == i) continue;
                out[c] = Arrays.copyOf(known, known.length + 1);
                out[c][known.length] = i;
            }
        }
        return out;
    }

    /** Is the text one that is worth reading? Most are not, and cost one look. */
    private static boolean mayBe(String text) {
        for (int i = 0; i < text.length(); i++) {
            char c = text.charAt(i);
            if (c == '.' && isDjango(text, i)) return true;
            if (c >= 128 || BY_FIRST[c] == null) continue;
            for (int w : BY_FIRST[c]) {
                String word = WORDS[w];
                boolean spaced = word.charAt(word.length() - 1) == ' ';
                int size = spaced ? word.length() - 1 : word.length();
                if (!text.regionMatches(true, i, word, 0, size)) continue;
                if (!spaced || (i + size < text.length() && DriverText.isSpace(text.charAt(i + size)))) return true;
            }
        }
        return false;
    }

    /** Django's {@code (0.001) }, whatever comes after it. */
    private static boolean isDjango(String text, int dot) {
        for (int i = dot + 1; i <= dot + 3; i++) if (i >= text.length() || !DriverText.isDigit(text.charAt(i))) return false;
        return text.startsWith(") ", dot + 4);
    }

    // ----- the logger -----

    // the loggers that only write queries, or where the queries go, by how their name starts
    static final List<String> LOGGERS = List.of("django.db.backends", "sqlalchemy.engine", "org.hibernate.sql", "org.hibernate.sql_slow", "org.hibernate.type",
            "org.hibernate.orm.jdbc", "microsoft.entityframeworkcore.database.command", "activerecord", "ecto", "gorm", "prisma", "typeorm", "sequelize", "knex", "drizzle", "doctrine");

    /** Is this the name of the logger of an ORM's queries? */
    static boolean isLogger(Object name) {
        if (!(name instanceof String)) return false;
        String n = ((String) name).toLowerCase(Locale.ROOT);
        for (String logger : LOGGERS) {
            if (n.startsWith(logger) && (n.length() == logger.length() || ".:".indexOf(n.charAt(logger.length())) >= 0)) return true;
        }
        return false;
    }

    /** Does the text start with a statement, after any comments? {@code gorm}: its first word may be misspelt. */
    static boolean isStatement(String text, boolean gorm) {
        QueryLog log = new QueryLog(text, DriverText.Known.NOTHING, false, null);
        int start = log.pastComments(0);
        return log.statements.isAt(start) || (gorm && log.isMisspelt(start));
    }

    /** The text without the colours of a terminal. */
    static String withoutColors(String text) {
        return COLOR.matcher(text).replaceAll("");
    }
}
