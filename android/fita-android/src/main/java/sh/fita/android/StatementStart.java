package sh.fita.android;

/**
 * Where a statement starts in a text. Its first word is not enough, because an app also writes {@code select a plan -
 * then pay} and {@code we update the app}: what follows it has to have the shape of one. The shapes are in {@code
 * contract/driver_text.json}, under {@code statements_about}.
 *
 * <p>By hand, and not with a {@code Pattern}: Android's counts other alphabets as letters, and takes a while on each
 * word. What a shape has further on in the text is looked for once ({@link Search}).
 */
final class StatementStart {
    // what comes after the table, by the statement
    private static final String[] INSERTED = {"as", "values", "select", "with", "default", "set", "overriding"};
    private static final String[] MERGED = {"using"};
    private static final String[] DELETED = {"where", "using", "order", "limit", "returning"};
    // the spaces between two words, at most
    private static final int SPACES = 20;
    // how long a table or what is between two words is, at most; and the same for a name between quotes, the columns of
    // a with, an alias and what comes between insert and into
    private static final int LONG = 300;
    private static final int QUOTED = 100;
    private static final int COLUMNS = 1000;
    private static final int ALIAS = 60;
    private static final int OPTION = 20;

    /** Is there something at this place? */
    private interface Shape {
        boolean is(int at);
    }

    /** The next word with a shape, by its first letter. It only goes forward, and each one is looked at once. */
    private final class Search {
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

    private final String text;
    private final Search sets = new Search('s', 's', this::isSet);
    private final Search passwords = new Search('p', 'i', at -> isOneOf(at, "password", "identified"));
    private final Search tables = new Search('f', 'f', this::isFrom);

    StatementStart(String text) {
        this.text = text;
    }

    /** Does a statement start at {@code from}? The table of a {@code select} comes before {@code before}. */
    boolean is(int from, int before) {
        int at = gap(from);
        switch (lower(at)) {
            case 'i': return isInsert(word(at, "insert"));
            case 'r': return isInto(word(at, "replace"));
            case 'm': return isTable(then(word(at, "merge"), "into"), end -> isAliased(end, MERGED));
            case 'u': return isUpdate(word(at, "update"));
            case 'd': return isTable(then(word(at, "delete"), "from"), end -> isAliased(end, DELETED));
            case 'w': return isWith(word(at, "with"));
            case 'c': return isCall(word(at, "call")) || isAccount(word(at, "create"));
            case 'a': return isAccount(word(at, "alter"));
            case 's': return isSelect(word(at, "select"), before);
            default: return false;
        }
    }

    /** The next first word of a statement from {@code from} on, whole, or the end of the text. */
    int nextFirstWord(int from) {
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
            case 'd': return isFirst(at, "delete");
            case 'w': return isFirst(at, "with");
            case 'c': return isFirst(at, "call") || isFirst(at, "create");
            case 'a': return isFirst(at, "alter");
            case 's': return isFirst(at, "select");
            default: return false;
        }
    }

    private boolean isFirst(int at, String word) {
        return startsWord(at) && space(word(at, word)) > 0;
    }

    /** Is what is at {@code at} the beginning of a word? The {@code n} of a line break written out is not one of its letters. */
    boolean startsWord(int at) {
        if (at == 0) return true;
        char before = text.charAt(at - 1);
        return !StatementValues.isInValue(before) || (isBreakLetter(before) && at > 1 && text.charAt(at - 2) == '\\');
    }

    // ----- the shapes. Each one gets where its first word ends, or -1 -----

    private boolean isInsert(int end) {
        int at = end;
        for (int words = 0; words <= 3 && at >= 0; words++) {
            if (isInto(at)) return true;
            at = run(spaced(at), OPTION, '_'); // insert or ignore into
        }
        return false;
    }

    private boolean isInto(int end) {
        return isTable(then(end, "into"), table -> {
            int at = gap(table);
            return charAt(at) == '(' || isOneOf(at, INSERTED);
        });
    }

    private boolean isUpdate(int end) {
        if (space(end) == 0) return false;
        for (int set = sets.next(end + 1); set < text.length(); set = sets.next(set + 1)) {
            // the spaces before the set may be of what is between it and the update
            int at = set;
            for (int i = 0; i < SPACES && spaceBefore(at) > 0; i++) {
                at -= spaceBefore(at);
                if (isNear(end, at)) return true;
            }
            if (at > gap(end)) return false; // and the next ones are further
        }
        return false;
    }

    private boolean isAccount(int end) {
        int user = Math.max(then(end, "user"), then(end, "role"));
        if (space(user) == 0) return false;
        for (int at = passwords.next(user + 1); at < text.length(); at = passwords.next(at + 1)) {
            if (isNear(user, at)) return true;
            if (at > gap(user)) return false;
        }
        return false;
    }

    private boolean isWith(int end) {
        return isTable(end, this::isAs) || isTable(then(end, "recursive"), this::isAs);
    }

    /** {@code (a, b) as not materialized (}, after the name. */
    private boolean isAs(int name) {
        int at = gap(name);
        if (charAt(at) == '(') {
            int close = at + 1;
            while (close < text.length() && close <= at + COLUMNS && text.charAt(close) != '(' && text.charAt(close) != ')') close++;
            if (close == at + 1 || charAt(close) != ')') return false;
            at = gap(close + 1);
        }
        at = word(at, "as");
        if (at < 0) return false;
        at = gap(at);
        if (charAt(at) == '(') return true;
        int not = spaced(word(at, "not"));
        int materialized = word(not < 0 ? at : not, "materialized");
        return materialized >= 0 && charAt(gap(materialized)) == '(';
    }

    private boolean isCall(int end) {
        int name = run(spaced(end), LONG, '.');
        return name >= 0 && charAt(name) == '(';
    }

    private boolean isSelect(int end, int before) {
        return space(end) > 0 && (isSelected(spaced(end)) || tables.next(end) < before);
    }

    /** What a {@code select} with no table starts with: a literal, a function or an operation. */
    private boolean isSelected(int at) {
        char c = charAt(at);
        char quote = c == '\\' ? charAt(at + 1) : c;
        if (isQuote(quote) || quote == '$') return true;
        if (c == '(') {
            int in = gap(at + 1);
            return isLiteral(in) || charAt(in) == '(' || isOneOf(in, "select");
        }
        // the first digit of a number is not in its limit
        boolean number = DriverText.isDigit(c);
        int end = run(at, number ? LONG + 1 : LONG, '.');
        if (end < 0) return false;
        int next = gap(end);
        char sign = charAt(next);
        if (!number && DriverText.isLetter(sign)) return false; // the most common one: select a plan
        if (sign == ',' || text.startsWith("::", next) || (number && sign == ')')) return true;
        if (number && next > end && (isOneOf(next, "as") || ("-+*/%".indexOf(sign) >= 0 && isLiteral(spaced(next + 1))))) return true;
        if (end > at + LONG) return false;
        return "(=<>|".indexOf(sign) >= 0 || text.startsWith("!=", next) || (next > end && "+*/%~".indexOf(sign) >= 0 && space(next + 1) > 0);
    }

    /** {@code from people}, with a space before it. */
    private boolean isFrom(int at) {
        int end = spaceBefore(at) > 0 ? word(at, "from") : -1;
        for (int i = 0; i < SPACES && space(end) > 0; i++) {
            end += space(end);
            char c = charAt(end);
            if (DriverText.isLetter(c) || c >= 0x80 || "\"`[(\\".indexOf(c) >= 0) return true;
        }
        return false;
    }

    /** {@code set name =}, with a space before it. */
    private boolean isSet(int at) {
        int end = spaceBefore(at) > 0 ? word(at, "set") : -1;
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

    // ----- the table -----

    /**
     * Is there a table after the spaces at {@code end}, with {@code after} where it ends? The name has no end of its
     * own, and a space written out may be the start of it: all of them are tried.
     */
    private boolean isTable(int end, Shape after) {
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
        char close = open == '[' ? ']' : open;
        int at = from + 1;
        while (at < text.length() && at <= from + QUOTED && text.charAt(at) != close && text.charAt(at) != '\n') at++;
        return at > from + 1 && charAt(at) == close ? at + 1 : -1;
    }

    /** One of {@code words} after the table, which may have another name before it. */
    private boolean isAliased(int table, String[] words) {
        int at = spaced(table);
        if (at < 0) return false;
        return isOneOf(at, words) || isOneOf(spaced(run(at, ALIAS, '_')), words)
                || isOneOf(spaced(run(spaced(then(table, "as")), ALIAS, '_')), words);
    }

    // ----- the words -----

    /** Is {@code at} up to {@link #LONG} characters after the spaces at {@code end}, on the same line? */
    private boolean isNear(int end, int at) {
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

    /** After {@code word}, in any case, or -1 when it is not at {@code at}. */
    private int word(int at, String word) {
        if (at < 0 || at + word.length() > text.length()) return -1;
        for (int i = 0; i < word.length(); i++) if ((text.charAt(at + i) | 0x20) != word.charAt(i)) return -1; // in any case
        return at + word.length();
    }

    /** The same, for the word after the spaces at {@code end}. */
    private int then(int end, String word) {
        return word(spaced(end), word);
    }

    /** Is one of {@code words} at {@code at}, whole up to its end? */
    private boolean isOneOf(int at, String... words) {
        for (String word : words) {
            int end = word(at, word);
            if (end >= 0 && !isWordChar(charAt(end))) return true;
        }
        return false;
    }

    /** After the letters, digits, _ and {@code other} at {@code at}; -1 with none, or with more than {@code max}. */
    private int run(int at, int max, char other) {
        if (at < 0) return -1;
        int end = at;
        while (end < text.length() && end <= at + max && (isWordChar(text.charAt(end)) || text.charAt(end) == other)) end++;
        return end == at || end > at + max ? -1 : end;
    }

    private boolean isLiteral(int at) {
        return at >= 0 && (isQuote(charAt(at)) || DriverText.isDigit(charAt(at)));
    }

    private static boolean isQuote(char c) {
        return c == '\'' || c == '"';
    }

    private static boolean isWordChar(char c) {
        return DriverText.isLetter(c) || DriverText.isDigit(c);
    }

    private char charAt(int at) {
        return at < text.length() ? text.charAt(at) : '\0';
    }

    private char lower(int at) {
        char c = charAt(at);
        return c >= 'A' && c <= 'Z' ? (char) (c + ('a' - 'A')) : c;
    }

    // ----- the spaces -----

    /** How long the space at {@code at} is: 1, 2 for one written out ({@code \n}, as in a {@code repr}; in any case, as the words), or 0. */
    private int space(int at) {
        if (at < 0 || at >= text.length()) return 0;
        char c = text.charAt(at);
        if (c == '\\') return isBreakLetter(lower(at + 1)) ? 2 : 0;
        return DriverText.isSpace(c) ? 1 : 0;
    }

    private int spaceBefore(int at) {
        if (at < 1) return 0;
        char c = text.charAt(at - 1);
        if (DriverText.isSpace(c)) return 1;
        return isBreakLetter(lower(at - 1)) && at > 1 && text.charAt(at - 2) == '\\' ? 2 : 0;
    }

    static boolean isBreakLetter(char c) {
        return c == 'n' || c == 'r' || c == 't';
    }

    /** After the spaces at {@code from}, if any. */
    private int gap(int from) {
        int at = from;
        for (int i = 0, n = space(at); i < SPACES && n > 0; i++, n = space(at)) at += n;
        return at;
    }

    /** The same, or -1 with no space. */
    private int spaced(int from) {
        return space(from) > 0 ? gap(from) : -1;
    }
}
