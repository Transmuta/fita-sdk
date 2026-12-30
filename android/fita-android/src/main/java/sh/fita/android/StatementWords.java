package sh.fita.android;

/**
 * The words of a statement, its tables and the spaces between them: what {@link StatementStart} and {@link
 * WholeStatement} tell one by.
 *
 * <p>By hand, and not with a {@code Pattern}: Android's counts other alphabets as letters, and takes a while on each
 * word. What a shape has further on in the text is looked for once ({@link Search}).
 */
class StatementWords {
    // the spaces between two words, at most
    static final int SPACES = 20;
    // how long a table or what is between two words is, at most; and the same for a name between quotes, the columns of
    // a with, an alias and what comes between insert and into
    static final int LONG = 300;
    private static final int QUOTED = 100;
    private static final int COLUMNS = 1000;
    private static final int ALIAS = 60;
    private static final int OPTION = 20;
    private static final int FUNCTION = 30;
    private static final String[] FUNCTIONS = {"cast", "convert", "sleep", "get_lock", "release_lock"};

    /** Is there something at this place? */
    interface Shape {
        boolean is(int at);
    }

    /** The next word with a shape, by its first letter. It only goes forward, and each one is looked at once. */
    final class Search {
        private final char letter;
        private final char other;
        private final Shape shape;
        private int found = -1;

        Search(char letter, char other, Shape shape) {
            this.letter = letter;
            this.other = other;
            this.shape = shape;
        }

        /** The first one from {@code from} on, or the end of the text. */
        int next(int from) {
            if (found >= from) return found;
            found = from;
            for (; found < text.length(); found++) {
                int c = text.charAt(found) | 0x20; // in any case
                if ((c == letter || c == other) && shape.is(found)) break;
            }
            return found;
        }
    }

    final String text;

    StatementWords(String text) {
        this.text = text;
    }

    /** The next first word of a statement from {@code from} on, with a space after it, or the end of the text. */
    final int nextFirstWord(int from) {
        int at = from;
        while (at < text.length() && !isFirstWord(at)) at++;
        return at;
    }

    private boolean isFirstWord(int at) {
        switch (text.charAt(at) | 0x20) {
            case 'i': return isFirst(at, "insert");
            case 'r': return isFirst(at, "replace");
            case 'm': return isFirst(at, "merge");
            case 'u': return isFirst(at, "update");
            case 'd': return isFirst(at, "delete") || isFirst(at, "do");
            case 'w': return isFirst(at, "with");
            case 'c': return isFirst(at, "call") || isFirst(at, "create");
            case 'a': return isFirst(at, "alter");
            case 's': return isFirst(at, "select");
            default: return false;
        }
    }

    private boolean isFirst(int at, String word) {
        return space(word(at, word)) > 0;
    }

    /** Is what is at {@code at} the beginning of a word? The {@code n} of a line break written out is not one of its letters. */
    final boolean startsWord(int at) {
        if (at == 0) return true;
        char before = text.charAt(at - 1);
        return !StatementValues.isInValue(before) || (isBreakLetter(before) && at > 1 && text.charAt(at - 2) == '\\');
    }

    // ----- what two statements share. Each one gets where its first word ends, or -1 -----

    /** {@code insert or ignore into people}, with {@code after} where the table ends. */
    final boolean isInsert(int end, Shape after) {
        int at = end;
        for (int words = 0; words <= 3 && at >= 0; words++) {
            if (isInto(at, after)) return true;
            at = run(spaced(at), OPTION, '_');
        }
        return false;
    }

    /** {@code replace low_priority into people}. */
    final boolean isReplace(int end, Shape after) {
        return isInto(end, after) || isInto(option(end, "low_priority", "delayed"), after);
    }

    /** {@code update or ignore}, {@code update low_priority ignore} and {@code update only}, with {@code after} where they end. */
    final boolean isUpdated(int end, Shape after) {
        int at = end;
        for (int words = 0; words <= 2 && at >= 0; words++) {
            if (after.is(at)) return true;
            int or = option(then(at, "or"), "abort", "fail", "ignore", "replace", "rollback");
            at = or >= 0 ? or : option(at, "low_priority", "ignore", "only");
        }
        return false;
    }

    /** {@code delete quick from only people}, with {@code after} where the table ends. */
    final boolean isDelete(int end, Shape after) {
        int at = end;
        for (int words = 0; words <= 3 && at >= 0; words++) {
            int from = then(at, "from");
            if (isTable(from, after) || isTable(then(from, "only"), after)) return true;
            at = option(at, "low_priority", "quick", "ignore");
        }
        return false;
    }

    /** After the one of {@code words} that follows the spaces at {@code end}, or -1. */
    private int option(int end, String... words) {
        int at = spaced(end);
        for (String word : words) if (space(word(at, word)) > 0) return word(at, word);
        return -1;
    }

    final boolean isInto(int end, Shape after) {
        return isTable(then(end, "into"), after);
    }

    /** {@code with people as (}, with {@code body} after the parenthesis. */
    final boolean isWith(int end, Shape body) {
        return isTable(end, name -> isAs(name, body)) || isTable(then(end, "recursive"), name -> isAs(name, body));
    }

    /** {@code (a, b) as not materialized (}, after the name. */
    private boolean isAs(int name, Shape body) {
        int at = gap(name);
        if (charAt(at) == '(') at = gap(groupEnd(at, COLUMNS));
        at = word(at, "as");
        if (at < 0) return false;
        at = gap(at);
        if (charAt(at) != '(') {
            int not = spaced(word(at, "not"));
            int materialized = word(not < 0 ? at : not, "materialized");
            at = materialized < 0 ? -1 : gap(materialized);
        }
        return charAt(at) == '(' && body.is(at + 1);
    }

    /** After the parenthesis that closes the one at {@code open}, with up to {@code max} characters in it, or -1. */
    final int groupEnd(int open, int max) {
        int close = open + 1;
        while (close < text.length() && close <= open + max && text.charAt(close) != '(' && text.charAt(close) != ')') close++;
        return close > open + 1 && charAt(close) == ')' ? close + 1 : -1;
    }

    /** MySQL's {@code do sleep(}: only its own functions, since an app also writes {@code do it (now)}. */
    final boolean isDo(int end) {
        int at = spaced(end);
        for (String function : FUNCTIONS) if (charAt(word(at, function)) == '(') return true;
        return charAt(run(word(at, "json_"), FUNCTION, '_')) == '(';
    }

    /** {@code name =} after the spaces at {@code from}. */
    final boolean isAssignment(int from) {
        int end = from;
        for (int i = 0; i < SPACES && space(end) > 0; i++) {
            end += space(end);
            if (isAssigned(end)) return true;
        }
        return false;
    }

    private boolean isAssigned(int from) {
        for (int at = from; at < from + LONG && at < text.length(); ) {
            if (text.charAt(at) == '=' || DriverText.isSpace(text.charAt(at))) return false;
            at++;
            if (charAt(gap(at)) == '=') return true;
        }
        return false;
    }

    /** Is {@code at} up to {@link #LONG} characters after the spaces at {@code end}, on the same line? */
    final boolean isNear(int end, int at) {
        int from = -1;
        int next = end;
        for (int i = 0; i < SPACES && space(next) > 0; i++) {
            next += space(next);
            if (next >= at) break;
            from = next;
        }
        if (from < 0 || at > from + LONG) return false;
        for (int i = from; i < at; i++) if (text.charAt(i) == '\n') return false;
        return true;
    }

    // ----- the table -----

    /**
     * Is there a table after the spaces at {@code end}, with {@code after} where it ends? The name has no end of its
     * own, and a space written out may be the start of it: all of them are tried.
     */
    final boolean isTable(int end, Shape after) {
        int at = end;
        for (int i = 0; i < SPACES && space(at) > 0; i++) {
            at += space(at);
            if (isTableAt(at, after)) return true;
        }
        return false;
    }

    private boolean isTableAt(int from, Shape after) {
        int at = from;
        for (int pieces = 0; pieces < LONG; pieces++) {
            at = pieceEnd(at);
            if (at < 0) return false;
            if (after.is(at)) return true;
        }
        return false;
    }

    /** After a name between quotes or brackets, or one character of a name without them; -1 with none. */
    private int pieceEnd(int from) {
        char open = charAt(from);
        if (from == text.length() || open == '(' || DriverText.isSpace(open)) return -1;
        if (open != '"' && open != '`' && open != '[') return from + 1;
        return quotedEnd(from, QUOTED);
    }

    /** After the name between quotes or brackets at {@code from}, or -1. */
    private int quotedEnd(int from, int max) {
        char close = text.charAt(from) == '[' ? ']' : text.charAt(from);
        int at = from + 1;
        while (at < text.length() && at <= from + max && text.charAt(at) != close && text.charAt(at) != '\n') at++;
        return at > from + 1 && charAt(at) == close ? at + 1 : -1;
    }

    /** Is {@code after} right after the table, or after the other name it has? */
    final boolean isBesideTable(int table, Shape after) {
        if (after.is(table)) return true;
        int alias = aliasEnd(spaced(table));
        int as = aliasEnd(spaced(then(table, "as")));
        return (alias >= 0 && after.is(alias)) || (as >= 0 && after.is(as));
    }

    /** Is {@code after} what follows the table, which may have another name before it? */
    final boolean isAliased(int table, Shape after) {
        int at = spaced(table);
        if (at < 0) return false;
        return after.is(at) || isSpaced(aliasEnd(at), after) || isSpaced(aliasEnd(spaced(then(table, "as"))), after);
    }

    private boolean isSpaced(int end, Shape after) {
        int at = spaced(end);
        return at >= 0 && after.is(at);
    }

    private int aliasEnd(int at) {
        char open = charAt(at);
        return open == '"' || open == '`' || open == '[' ? quotedEnd(at, ALIAS) : run(at, ALIAS, '_');
    }

    // ----- the words -----

    /** After {@code word}, in any case, or -1 when it is not at {@code at}. */
    final int word(int at, String word) {
        if (at < 0 || at + word.length() > text.length()) return -1;
        for (int i = 0; i < word.length(); i++) if (lower(at + i) != word.charAt(i)) return -1;
        return at + word.length();
    }

    /** The same, for the word after the spaces at {@code end}. */
    final int then(int end, String word) {
        return word(spaced(end), word);
    }

    /** Is one of {@code words} at {@code at}, whole up to its end? */
    final boolean isOneOf(int at, String... words) {
        for (String word : words) {
            int end = word(at, word);
            if (end >= 0 && !isWordChar(charAt(end))) return true;
        }
        return false;
    }

    /** After the letters, digits, _ and {@code other} at {@code at}; -1 with none, or with more than {@code max}. */
    final int run(int at, int max, char other) {
        if (at < 0) return -1;
        int end = at;
        while (end < text.length() && end <= at + max && (isWordChar(text.charAt(end)) || text.charAt(end) == other)) end++;
        return end == at || end > at + max ? -1 : end;
    }

    static boolean isWordChar(char c) {
        return DriverText.isLetter(c) || DriverText.isDigit(c);
    }

    /** The character at {@code at}, or 0 outside the text. */
    final char charAt(int at) {
        return at >= 0 && at < text.length() ? text.charAt(at) : '\0';
    }

    final char lower(int at) {
        char c = charAt(at);
        return c >= 'A' && c <= 'Z' ? (char) (c + ('a' - 'A')) : c;
    }

    // ----- the spaces -----

    /** How long the space at {@code at} is: 1, 2 for one written out ({@code \n}, as in a {@code repr}; in any case, as the words), or 0. */
    final int space(int at) {
        if (at < 0 || at >= text.length()) return 0;
        char c = text.charAt(at);
        if (c == '\\') return isBreakLetter(lower(at + 1)) ? 2 : 0;
        return DriverText.isSpace(c) ? 1 : 0;
    }

    final int spaceBefore(int at) {
        if (at < 1) return 0;
        char c = text.charAt(at - 1);
        if (DriverText.isSpace(c)) return 1;
        return isBreakLetter(lower(at - 1)) && at > 1 && text.charAt(at - 2) == '\\' ? 2 : 0;
    }

    static boolean isBreakLetter(char c) {
        return c == 'n' || c == 'r' || c == 't';
    }

    /** After the spaces at {@code from}, if any. */
    final int gap(int from) {
        int at = from;
        for (int i = 0, n = space(at); i < SPACES && n > 0; i++, n = space(at)) at += n;
        return at;
    }

    /** The same, or -1 with no space. */
    final int spaced(int from) {
        return space(from) > 0 ? gap(from) : -1;
    }
}
