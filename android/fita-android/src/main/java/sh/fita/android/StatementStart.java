package sh.fita.android;

/**
 * Where a statement starts in a text. Its first word is not enough, because an app also writes {@code select a plan -
 * then pay} and {@code we update the app}: what follows it has to have the shape of one. The shapes are in {@code
 * contract/driver_text.json}, under {@code statements_about}.
 */
final class StatementStart extends StatementWords {
    // what comes after the table, by the statement
    private static final String[] INSERTED = {"as", "values", "select", "with", "default", "set", "overriding"};
    private static final String[] DELETED = {"where", "using", "order", "limit", "returning"};

    private final Search sets = new Search('s', 's', this::isSet);
    private final Search passwords = new Search('p', 'i', at -> isOneOf(at, "password", "identified"));
    private final Search tables = new Search('f', 'f', this::isFrom);

    StatementStart(String text) {
        super(text);
    }

    /** Does a statement start at {@code from}? The table of a {@code select} comes before {@code before}. */
    boolean is(int from, int before) {
        int at = gap(from);
        switch (lower(at)) {
            case 'i': return isInsert(word(at, "insert"), this::isInserted);
            case 'r': return isReplace(word(at, "replace"), this::isInserted);
            case 'm': return isTable(then(word(at, "merge"), "into"), table -> isAliased(table, end -> isOneOf(end, "using")));
            case 'u': return isUpdate(word(at, "update"));
            case 'd': return isDelete(word(at, "delete"), table -> isAliased(table, end -> isOneOf(end, DELETED))) || isDo(word(at, "do"));
            case 'w': return isWith(word(at, "with"), body -> true);
            case 'c': return isCall(word(at, "call")) || isAccount(word(at, "create"));
            case 'a': return isAccount(word(at, "alter"));
            case 's': return isSelect(word(at, "select"), before);
            default: return false;
        }
    }

    // ----- the shapes. Each one gets where its first word ends, or -1 -----

    private boolean isInserted(int table) {
        int at = gap(table);
        return charAt(at) == '(' || isOneOf(at, INSERTED);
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
            if ((StatementValues.isInValue(c) && !DriverText.isDigit(c)) || "\"`[(\\".indexOf(c) >= 0) return true;
        }
        return false;
    }

    /** {@code set name =}, with a space before it. */
    private boolean isSet(int at) {
        return spaceBefore(at) > 0 && isAssignment(word(at, "set"));
    }

    private boolean isLiteral(int at) {
        return at >= 0 && (isQuote(charAt(at)) || DriverText.isDigit(charAt(at)));
    }

    private static boolean isQuote(char c) {
        return c == '\'' || c == '"';
    }
}
