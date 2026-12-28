package sh.fita;

import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Where a statement starts in a text ({@code contract/driver_text.json}, {@code statements_about}). The first word is not
 * enough: "select a plan" and "update the app" are not one.
 *
 * <p>Every repetition has a limit, and so the search costs the same for each place it is tried at. The table of a
 * {@code select} is looked for only going forward.
 */
final class StatementStart {
    // what JavaScript, where the rule comes from, has as a space
    static final String SPACES = "\\t-\\r \\u00a0\\u1680\\u2000-\\u200a\\u2028\\u2029\\u202f\\u205f\\u3000\\ufeff";
    /** What is part of a word, or of a value when it comes after a quote. */
    static final String IN_VALUE = "A-Za-z0-9_\\x{80}-\\x{10FFFF}";
    // a space, or one written out, as in a text shown as code
    private static final String SPACE = "(?:[" + SPACES + "]|\\\\[nrtNRT])";
    private static final String GAP = SPACE + "{1,20}";
    private static final String MAYBE = SPACE + "{0,20}";
    private static final String WORD_END = "(?![A-Za-z0-9_])";
    // "public"."full name", users, `shop`.`users`, [users]
    private static final String TABLE =
            "(?:\"[^\"\\n]{1,100}\"|`[^`\\n]{1,100}`|\\[[^\\]\\n]{1,100}\\]|[^" + SPACES + "\"`(\\[]){1,300}";
    private static final String ALIAS = "(?:" + GAP + "(?:(?i:as)" + GAP + ")?[A-Za-z0-9_]{1,60})?";

    private static final Pattern STATEMENT = Pattern.compile(MAYBE + "(?:"
            + "(?:(?i:insert)(?:" + GAP + "[A-Za-z0-9_]{1,20}){0,3}|(?i:replace))" + GAP + "(?i:into)" + GAP + TABLE + MAYBE
            + "(?:\\(|(?i:as|values|select|with|default|set|overriding)" + WORD_END + ")"
            + "|(?i:merge)" + GAP + "(?i:into)" + GAP + TABLE + ALIAS + GAP + "(?i:using)" + WORD_END
            + "|(?i:delete)" + GAP + "(?i:from)" + GAP + TABLE + ALIAS + GAP + "(?i:where|using|order|limit|returning)" + WORD_END
            + "|(?i:with)" + GAP + "(?:(?i:recursive)" + GAP + ")?" + TABLE + MAYBE + "(?:\\([^()]{1,1000}\\)" + MAYBE + ")?(?i:as)" + MAYBE
            + "(?:(?:(?i:not)" + GAP + ")?(?i:materialized)" + MAYBE + ")?\\("
            + "|(?i:call)" + GAP + "[A-Za-z0-9_.]{1,300}\\("
            + "|(?i:create|alter)" + GAP + "(?i:user|role)" + GAP + "[^\\n]{1,300}?(?i:password|identified)" + WORD_END
            + "|((?i:select))(?=" + SPACE + "))");
    private static final String COLUMN = "(?i:set)" + GAP + "[^" + SPACES + "=]{1,300}" + MAYBE + "=";
    private static final Pattern UPDATE = Pattern.compile(MAYBE + "(?i:update)" + GAP + "[^\\n]{1,300}?" + GAP + COLUMN);
    private static final Pattern SET = Pattern.compile(SPACE + COLUMN);
    // how far from the start of an update its set is, at most: the table and three spaces of 20 pieces
    private static final int TO_SET = 300 + 3 * 40 + 6;
    // what a select starts with when it reads from no table: a literal, a function or an operation
    private static final Pattern SELECTED = Pattern.compile(GAP + "(?:\\\\?['\"$]"
            + "|\\(" + MAYBE + "(?:['\"0-9(]|(?i:select)" + WORD_END + ")"
            + "|[0-9][A-Za-z0-9_.]{0,300}(?:" + MAYBE + "(?:[,)]|::)|" + GAP + "(?:(?i:as)" + WORD_END + "|[-+*/%]" + GAP + "['\"0-9]))"
            + "|[A-Za-z0-9_.]{1,300}(?:" + MAYBE + "(?:[,(=<>|]|!=|::)|" + GAP + "[+*/%~]" + GAP + "))");
    private static final Pattern FROM = Pattern.compile(SPACE + "(?i:from)" + GAP + "[\"`\\[(\\\\A-Za-z_\\x{80}-\\x{10FFFF}]");
    // Hibernate's own language, with the name of a class: from Person p where …, delete Person p where …
    private static final Pattern HQL = Pattern.compile(
            MAYBE + "(?i:from|delete)" + GAP + "(?:(?i:from)" + GAP + ")?(?:[A-Za-z0-9_$]{1,100}\\.){0,20}[A-Z][A-Za-z0-9_$]{0,100}"
                    + ALIAS + GAP + "(?:['\"]|(?i:where|join|left|right|inner|order|group)" + WORD_END + ")");

    private final int length;
    private final Matcher statement;
    private final Matcher update;
    private final Matcher sets;
    private final Matcher selected;
    private final Matcher from;
    private final Matcher hql;
    // the next ones of the text, looked for only once
    private int table = -1;
    private int set = -1;

    StatementStart(String text) {
        length = text.length();
        statement = STATEMENT.matcher(text);
        update = UPDATE.matcher(text);
        sets = SET.matcher(text);
        selected = SELECTED.matcher(text);
        from = FROM.matcher(text);
        hql = HQL.matcher(text);
    }

    boolean isAt(int at) {
        return isAt(at, length);
    }

    /** Does a statement start at {@code at}? The table of a {@code select} comes before {@code end}. */
    boolean isAt(int at, int end) {
        if (!statement.region(at, length).lookingAt()) return isUpdate(at);
        if (statement.group(1) == null) return true;
        int after = statement.end();
        if (selected.region(after, length).lookingAt()) return true;
        if (table < after) table = find(from, after, length);
        return table < end;
    }

    /** Without a {@code set} and its column near it, there is nothing to read. */
    private boolean isUpdate(int at) {
        if (set < at) set = find(sets, at, length);
        return set < length && set <= at + TO_SET && update.region(at, length).lookingAt();
    }

    boolean isHql(int at) {
        return hql.region(at, length).lookingAt();
    }

    /** Where the pattern is from {@code from} on, or {@code length}, the end of the text. */
    static int find(Matcher matcher, int from, int length) {
        return from <= length && matcher.find(from) ? matcher.start() : length;
    }
}
