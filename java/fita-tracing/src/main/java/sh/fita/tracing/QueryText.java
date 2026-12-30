package sh.fita.tracing;

import java.util.ArrayList;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * The query of a database span ({@code db.query.text}, {@code db.statement}) without the values written in it
 * ({@code contract/driver_text.json}, {@code queries}): the app writes some by hand, and some instrumentations put
 * each parameter in the place of its placeholder. What the query does stays: the words, the names and the
 * placeholders. No option lets a value through.
 *
 * <p>It goes forward over the text, once, and an end that is not there takes everything up to the end.
 */
final class QueryText {
    private static final String[] QUERIES = {"db.query.text", "db.statement"};
    private static final String[] OPERATIONS = {"db.operation.name", "db.operation"};

    // the systems by how their name starts, as in the contract
    private static final String[] LIKE_MYSQL = {"mysql", "mariadb", "bigquery", "gcp.bigquery", "neo4j"};
    private static final String[] PLAIN_BACKSLASH = {
        "postgres", "sqlite", "mssql", "microsoft.sql_server", "oracle", "cockroachdb", "db2", "ibm.db2", "h2", "hsqldb", "derby",
    };
    private static final String[] DOCUMENTS = {"mongodb", "elasticsearch", "opensearch", "dynamodb", "aws.dynamodb", "couchdb"};
    private static final String[] LIKE_REDIS = {"redis", "valkey", "memcached"};
    private static final String MONGODB = "mongodb";

    // what goes out is at most this size (the main package cuts it there), and what comes after it is not read
    private static final int MAX_OUT = 32 * 1024;
    // how long a name between quotes, a command and the start of a key are
    private static final int NAME = 300;
    private static final int COMMAND = 30;
    private static final int KEY = 40;

    // a space, or one written out, as in a text shown as code
    private static final String SPACE = "(?:[\\t-\\r \\u0085\\u00a0\\u1680\\u2000-\\u200a\\u2028\\u2029\\u202f\\u205f\\u3000\\ufeff]|\\\\[nrtNRT])";
    private static final Pattern AFTER_ESCAPE = Pattern.compile("(?:^|[^A-Za-z0-9_$])(?i:escape)" + SPACE + "{0,20}\\z");
    private static final Pattern TABLE = Pattern.compile("(?<![A-Za-z0-9_])(?i:from|into|update|join|table)" + SPACE + "{1,20}\\\\?");

    private static final Pattern UPDATED = Pattern.compile("(?i:update)" + SPACE + "{1,20}(?:(?:(?i:or)" + SPACE + "{1,20}"
            + "(?i:abort|fail|ignore|replace|rollback)|(?i:low_priority|ignore|only))" + SPACE + "{1,20}){0,2}\\\\?");

    /** Is the name of the first table between backticks? */
    private static boolean isTableInBackticks(String text) {
        if (text.indexOf('`') < 0) return false;
        Matcher table = TABLE.matcher(text);
        if (!table.find()) return false;
        if (text.startsWith("`", table.end())) return true;
        // update or ignore `people`: the words between are not the name
        Matcher updated = UPDATED.matcher(text).region(table.start(), text.length());
        return updated.lookingAt() && text.startsWith("`", updated.end());
    }

    /** What a backslash does in a text of the query. */
    private enum Backslash { ESCAPES, PLAIN, UNKNOWN }

    private final String text;
    private final boolean mysql;
    // whether what is between double quotes is a text, and not a name
    private final boolean texts;
    private final Backslash backslash;
    // where the piece just read ends, and what goes in its place: null when it stays
    private int end;
    private String instead;
    // of a document of MongoDB: whether its first text is still to come, and what the span says it does
    private boolean first;
    private String operation = "";

    private QueryText(String text, String system) {
        this.text = text;
        mysql = startsWithAny(system, LIKE_MYSQL);
        // SQLite takes a text between double quotes, and GORM writes its values so
        texts = mysql || isTableInBackticks(text);
        backslash = mysql ? Backslash.ESCAPES : startsWithAny(system, PLAIN_BACKSLASH) ? Backslash.PLAIN : Backslash.UNKNOWN;
    }

    /**
     * The name of the span, without the values of its queries, which leave {@code attributes} too: some instrumentations
     * name the span after the beginning of the query. A command nobody knows is what somebody sent, and leaves the
     * operation and the name.
     */
    static String hideSpan(String name, Map<String, Object> attributes) {
        Object said = attributes.get("db.system.name");
        if (said == null) said = attributes.get("db.system");
        String system = said instanceof String ? ((String) said).toLowerCase(Locale.ROOT) : "";
        boolean redis = startsWithAny(system, LIKE_REDIS);
        List<String> own = texts(attributes, QUERIES);
        List<String> operations = redis || system.startsWith(MONGODB) ? texts(attributes, OPERATIONS) : List.of();
        if (own.isEmpty() && operations.isEmpty()) return name;

        String operation = operations.isEmpty() ? "" : (String) attributes.get(operations.get(0));
        Set<String> unknown = new LinkedHashSet<>();
        for (String key : operations) {
            for (String word : words((String) attributes.get(key))) {
                if (!word.equals("?") && !(redis ? Commands.isRedis(word) : Commands.isMongodb(word))) unknown.add(word);
            }
        }
        boolean written = name.indexOf('\'') >= 0 || name.indexOf('"') >= 0;
        for (String key : own) {
            String query = (String) attributes.get(key);
            written |= query.startsWith(name);
            attributes.put(key, hideValues(query, system, operation));
            if (!redis) continue;
            List<String> words = words(query.substring(0, Math.min(query.length(), MAX_OUT)));
            if (!words.isEmpty() && !words.get(0).equals("?") && !Commands.isRedis(words.get(0))) unknown.add(words.get(0));
        }
        String safe = written ? hideValues(name, system, operation) : name;
        for (String word : unknown) {
            for (String as : new String[] {word, word.toUpperCase(Locale.ROOT), word.toLowerCase(Locale.ROOT)}) {
                safe = hideWord(safe, as);
                for (String key : operations) attributes.put(key, hideWord((String) attributes.get(key), as));
            }
        }
        return safe;
    }

    private static List<String> texts(Map<String, Object> attributes, String[] keys) {
        List<String> out = new ArrayList<>();
        for (String key : keys) if (attributes.get(key) instanceof String) out.add(key);
        return out;
    }

    private static List<String> words(String text) {
        List<String> out = new ArrayList<>();
        for (int at = spaces(text, 0); at < text.length(); ) {
            int to = at;
            while (to < text.length() && !isSpace(text.charAt(to))) to++;
            out.add(text.substring(at, to));
            at = spaces(text, to);
        }
        return out;
    }

    /** The text with {@code word} as {@code ?}, where it is a whole word. */
    private static String hideWord(String text, String word) {
        StringBuilder out = new StringBuilder();
        int done = 0;
        for (int i = text.indexOf(word); i >= 0; i = text.indexOf(word, i + word.length())) {
            int to = i + word.length();
            if ((i > 0 && isInValue(text.charAt(i - 1))) || (to < text.length() && isInValue(text.charAt(to)))) continue;
            out.append(text, done, i).append('?');
            done = to;
        }
        return out.append(text, done, text.length()).toString();
    }

    /** The query without the values in it. {@code operation} is what the span says it does, or an empty text. */
    static String hideValues(String query, String system, String operation) {
        return MainPackage.aroundSecrets(query, text -> withoutValues(text, system, operation));
    }

    private static String withoutValues(String query, String system, String operation) {
        String name = system.toLowerCase(Locale.ROOT);
        if (startsWithAny(name, LIKE_REDIS)) return command(query);
        boolean mongodb = name.startsWith(MONGODB);
        int first = spaces(query, 0);
        QueryText q = new QueryText(query, name);
        if (first < query.length() && "{[".indexOf(query.charAt(first)) >= 0) {
            q.first = mongodb;
            q.operation = operation;
            return q.rewrite(true);
        }
        return mongodb ? mongodb(query, first) : q.rewrite(startsWithAny(name, DOCUMENTS));
    }

    /** MongoDB, as a text: {@code find users {…}}, {@code users.find({…})}. */
    private static String mongodb(String query, int first) {
        int to = first;
        while (to < query.length() && !isSpace(query.charAt(to)) && "{[".indexOf(query.charAt(to)) < 0) to++;
        if (to == first) return query;
        String word = query.substring(first, to);
        int call = word.indexOf('(');
        if (call >= 0) word = word.substring(0, call);
        if (Commands.isMongodb(word.substring(word.lastIndexOf('.') + 1))) return new QueryText(query, MONGODB).rewrite(true);
        return "?" + new QueryText(query.substring(to), MONGODB).rewrite(true);
    }

    private String rewrite(boolean document) {
        StringBuilder out = new StringBuilder();
        int done = 0;
        int at = 0;
        while (at < text.length() && out.length() + at - done <= MAX_OUT) {
            instead = null;
            if (document) document(at);
            else sql(at);
            end = Math.min(end, text.length());
            if (instead != null) {
                out.append(text, done, at).append(instead);
                done = end;
            }
            at = end;
        }
        return out.append(text, done, at).toString();
    }

    private void keep(int to) {
        end = to;
    }

    private void hide(int to, String mark) {
        end = to;
        instead = mark;
    }

    // ----- SQL -----

    private void sql(int at) {
        char c = text.charAt(at);
        char next = charAt(at + 1);
        char before = charAt(at - 1);
        if (c == '\'' || (c == '"' && texts)) hide(textEnd(at + 1, c, backslash), "?");
        else if (c == '"' || c == '`') name(at, c);
        else if (c == '-' && next == '-' && (!mysql || at + 2 >= text.length() || isSpace(text.charAt(at + 2)))) hide(lineEnd(at), mysql ? "-- ?" : "--?");
        else if (c == '#' && mysql) hide(lineEnd(at), "#?");
        // #tmp1 is a name in SQL Server, and #7 is not in any
        else if (c == '#' && isDigit(next)) hide(numberEnd(at + 1), "#?");
        else if (c == '/' && next == '*') comment(at);
        else if ((c == '$' || c == '?' || (c == ':' && !isInValue(before))) && isDigit(next)) keep(digitsEnd(at + 1));
        else if (c == '$' && tagEnd(at) > at) hide(past(text.substring(at, tagEnd(at)), tagEnd(at)), "?");
        else if (isDigit(c)) hide(numberEnd(at), "?");
        else if (c == '.' && isDigit(next)) {
            // users.2fa: the name goes on
            if (isInValue(before) || before == '"' || before == '`' || before == ']') keep(wordEnd(at + 1));
            else hide(numberEnd(at), "?");
        } else word(at);
    }

    /** Between double quotes or backticks: a name, or a value, which SQLite takes there. */
    private void name(int at, char quote) {
        int close = text.indexOf(quote, at + 1);
        if (close < 0) hide(text.length(), "?");
        else if (close == at + 1 || isName(at + 1, close)) keep(close + 1);
        else hide(close + 1, "?");
    }

    /** A comment, which may have others inside it. */
    private void comment(int at) {
        int depth = 1;
        int i = at + 2;
        while (i < text.length() && depth > 0) {
            if (text.startsWith("/*", i)) depth++;
            else if (text.startsWith("*/", i)) depth--;
            else {
                i++;
                continue;
            }
            i += 2;
        }
        hide(i, i >= at + 4 && text.startsWith("*/", i - 2) ? "/*?*/" : "/*?");
    }

    /** A word, or the prefix of a text: {@code E'…'}, {@code N'…'}, {@code U&'…'} and Oracle's {@code q'[…]'}. */
    private void word(int at) {
        int to = wordEnd(at);
        if (to == at) {
            keep(at + 1);
            return;
        }
        String word = to - at <= 2 ? text.substring(at, to).toLowerCase(Locale.ROOT) : "";
        if (word.equals("u") && text.startsWith("&'", to)) hide(textEnd(to + 2, '\'', backslash), "?");
        else if (charAt(to) != '\'' || word.isEmpty()) keep(to);
        else if (word.equals("q") || word.equals("nq")) {
            char open = charAt(to + 1);
            int pair = "[(<{".indexOf(open);
            hide(past((pair < 0 ? open : "])>}".charAt(pair)) + "'", to + 2), "?");
        } else if (word.equals("e")) hide(textEnd(to + 1, '\'', Backslash.ESCAPES), "?");
        else if (word.equals("n") || word.equals("x") || word.equals("b")) hide(textEnd(to + 1, '\'', backslash), "?");
        else keep(to);
    }

    /** {@code like '%a%' escape '\'}: right after that word, the backslash is the whole value, and escapes no quote. */
    private boolean isEscapeMark(int from, char quote) {
        return charAt(from) == '\\' && charAt(from + 1) == quote && charAt(from + 2) != quote
                && AFTER_ESCAPE.matcher(text.substring(Math.max(0, from - 50), from - 1)).find();
    }

    /** After the quote that closes the text that starts at {@code from}. */
    private int textEnd(int from, char quote, Backslash how) {
        if (isEscapeMark(from, quote)) return from + 2;
        for (int i = from; i < text.length(); i++) {
            char c = text.charAt(i);
            boolean twice = charAt(i + 1) == quote;
            if (c == '\\' && how != Backslash.PLAIN) {
                // where this text ends depends on the database, and nobody said which one it is
                if (how == Backslash.UNKNOWN && twice) return text.length();
                if (how == Backslash.ESCAPES || charAt(i + 1) == '\\') i++;
            } else if (c == quote) {
                if (twice) i++;
                else if (!isInValue(charAt(i + 1))) return i + 1;
            }
        }
        return text.length();
    }

    private int numberEnd(int at) {
        int i = at + 1;
        while (i < text.length() && (isWord(text.charAt(i)) || text.charAt(i) == '.')) i++;
        boolean exponent = "eE".indexOf(text.charAt(i - 1)) >= 0 && !text.regionMatches(true, at, "0x", 0, 2);
        return exponent && "+-".indexOf(charAt(i)) >= 0 && isDigit(charAt(i + 1)) ? digitsEnd(i + 1) : i;
    }

    private int digitsEnd(int from) {
        int i = from;
        while (isDigit(charAt(i))) i++;
        return i;
    }

    /** After the {@code $$} or {@code $tag$} at {@code at}, or {@code at} itself. */
    private int tagEnd(int at) {
        int i = at + 1;
        if (!isDigit(charAt(i))) while (isInValue(charAt(i))) i++;
        return charAt(i) == '$' ? i + 1 : at;
    }

    // ----- a document -----

    private void document(int at) {
        char c = text.charAt(at);
        if (c == '"' || c == '\'') {
            int close = at + 1;
            while (close < text.length() && text.charAt(close) != c) close += text.charAt(close) == '\\' ? 2 : 1;
            boolean field = close > at + 1 && close < text.length() && charAt(spaces(text, close + 1)) == ':' && isName(at + 1, close);
            boolean command = first && field;
            first = false;
            if (!field) hide(close + 1, "\"?\"");
            else if (command) command(at + 1, close);
            else keep(close + 1);
            return;
        }
        boolean sign = c == '-' || c == '.';
        if (isDigit(sign ? charAt(at + 1) : c)) hide(numberEnd(c == '-' ? at + 1 : at), "\"?\"");
        else {
            if (c != '{' && c != '[' && !isSpace(c)) first = false;
            keep(Math.max(wordEnd(at), at + 1));
        }
    }

    /** The first field of a command, whose value may be the name of the collection. */
    private void command(int from, int close) {
        String field = text.substring(from, close);
        keep(close + 1);
        if (!operation.isEmpty() && !operation.equals(field)) return;
        // a command that is not one is what somebody sent
        if (!operation.isEmpty() && !Commands.isMongodb(field)) {
            hide(close + 1, "\"?\"");
            return;
        }
        int colon = spaces(text, close + 1);
        int open = spaces(text, colon + 1);
        if ("\"'".indexOf(charAt(open)) < 0 || !Commands.ON_COLLECTION.contains(field.toLowerCase(Locale.ROOT))) return;
        int end = text.indexOf(text.charAt(open), open + 1);
        if (end > open + 1 && isName(open + 1, end)) keep(end + 1);
    }

    // ----- a command -----

    private static String command(String text) {
        if (text.length() <= MAX_OUT && isHidden(text)) return text;
        QueryText q = new QueryText(text, "");
        int start = spaces(text, 0);
        int to = q.commandEnd(start);
        if (to == start || (to < text.length() && !isSpace(text.charAt(to)))) return "?";
        String name = text.substring(start, to);
        if (!Commands.isRedis(name)) return "?";
        int argument = spaces(text, to);
        if (argument == text.length()) return name;
        // the start of the key: a letter, then letters, _ and -, and a colon
        int key = argument;
        while (key < argument + KEY && isKey(q.charAt(key), key > argument)) key++;
        boolean prefix = key > argument && q.charAt(key) == ':' && !name.equalsIgnoreCase("auth");
        return name + " " + (prefix ? text.substring(argument, key + 1) : "") + "?";
    }

    /** Is every line only a known command and {@code ?} marks? */
    private static boolean isHidden(String text) {
        QueryText q = new QueryText(text, "");
        for (int line = 0; line <= text.length(); ) {
            int i = q.commandEnd(line);
            if (!Commands.isRedis(text.substring(line, i))) return false;
            while (text.startsWith(" ?", i)) i += 2;
            if (i < text.length() && text.charAt(i) != '\n') return false;
            line = i + 1;
        }
        return true;
    }

    private int commandEnd(int from) {
        if (!isLetter(charAt(from))) return from;
        int i = from + 1;
        while (i < from + COMMAND && (isWord(charAt(i)) || charAt(i) == '.' || charAt(i) == '-')) i++;
        return i;
    }

    private static boolean isKey(char c, boolean after) {
        return isLetter(c) || (after && (c == '_' || c == '-'));
    }

    // ----- the text -----

    /** The character at {@code at}, or 0 outside the text, which is none of those looked for. */
    private char charAt(int at) {
        return at >= 0 && at < text.length() ? text.charAt(at) : 0;
    }

    private int lineEnd(int from) {
        int at = text.indexOf('\n', from);
        return at < 0 ? text.length() : at;
    }

    /** After the first {@code mark} from {@code from} on, or the end of the text. */
    private int past(String mark, int from) {
        int at = text.indexOf(mark, from);
        return at < 0 ? text.length() : at + mark.length();
    }

    private int wordEnd(int from) {
        int i = from;
        while (isInValue(charAt(i)) || (i < text.length() && "$@#".indexOf(text.charAt(i)) >= 0)) i++;
        return i;
    }

    private boolean isName(int from, int to) {
        if (to - from > NAME) return false;
        for (int i = from; i < to; i++) if (!isWord(text.charAt(i)) && ".$ -".indexOf(text.charAt(i)) < 0) return false;
        return true;
    }

    private static int spaces(String text, int from) {
        int at = from;
        while (at < text.length() && isSpace(text.charAt(at))) at++;
        return at;
    }

    private static boolean startsWithAny(String text, String[] starts) {
        for (String start : starts) if (text.startsWith(start)) return true;
        return false;
    }

    /** What a quote before it is part of the value: {@code 'O'Brien'}, which nobody escaped. */
    private static boolean isInValue(char c) {
        return isWord(c) || (c >= '\u0080' && !isSpace(c));
    }

    private static boolean isWord(char c) {
        return isLetter(c) || isDigit(c) || c == '_';
    }

    private static boolean isLetter(char c) {
        return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
    }

    private static boolean isDigit(char c) {
        return c >= '0' && c <= '9';
    }

    private static boolean isSpace(char c) {
        return (c >= '\t' && c <= '\r') || c == '\u0085' || Character.isSpaceChar(c) || c == '\ufeff';
    }
}
