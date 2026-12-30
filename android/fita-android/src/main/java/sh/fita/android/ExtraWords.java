package sh.fita.android;

/**
 * The statements with more words before the table than the plain ones ({@code update or ignore}, {@code delete quick}),
 * and {@code merge}. Without their first word, what follows them may be read otherwise.
 */
final class ExtraWords extends StatementWords {
    private static final int OPTIONS = 3; // the words between insert and into
    private static final int OPTION = 20;

    private final Search joins = new Search('j', 'j', at -> !isWordChar(charAt(at - 1)) && isOneOf(at, "join"));

    private ExtraWords(String text) {
        super(text);
    }

    /** The text with an {@code x} in the place of each letter of their first word. */
    static String blank(String text) {
        ExtraWords words = new ExtraWords(text);
        StringBuilder out = null;
        for (int at = words.nextFirstWord(0); at < text.length(); at = words.nextFirstWord(at + 1)) {
            int end = isWordChar(words.charAt(at - 1)) ? -1 : words.end(at);
            if (end < 0) continue;
            if (out == null) out = new StringBuilder(text);
            for (int i = at; i < end; i++) out.setCharAt(i, 'x');
        }
        return out == null ? text : out.toString();
    }

    /** Where the first word at {@code at} ends, or -1 when the statement is a plain one. */
    private int end(int at) {
        int end;
        switch (lower(at)) {
            case 'm':
                end = word(at, "merge");
                return isOneOf(spaced(end), "into") ? end : -1;
            case 'u':
                end = word(at, "update");
                return isOneOf(spaced(end), "or", "low_priority", "ignore", "only") || isJoined(end) ? end : -1;
            case 'd':
                end = word(at, "delete");
                return isOneOf(spaced(end), "low_priority", "quick", "ignore") || isOneOf(spaced(then(end, "from")), "only") ? end : -1;
            case 'r':
                end = word(at, "replace");
                return isOneOf(spaced(end), "low_priority", "delayed") ? end : -1;
            case 'i':
                end = word(at, "insert");
                return isRenamed(end) ? end : -1;
            default: return -1;
        }
    }

    private boolean isJoined(int end) {
        if (space(end) == 0) return false;
        for (int join = joins.next(end + 1); join < text.length(); join = joins.next(join + 1)) {
            if (isNear(end, join)) return true;
            if (join > gap(end)) return false; // and the next ones are further
        }
        return false;
    }

    /** {@code insert or ignore into people as p}. */
    private boolean isRenamed(int end) {
        int at = end;
        for (int words = 0; words <= OPTIONS && at >= 0; words++) {
            if (isAs(spaced(then(at, "into")))) return true;
            at = run(spaced(at), OPTION, '_');
        }
        return false;
    }

    /** The table that starts at {@code from} has no space, and one written out may be of it or after it. */
    private boolean isAs(int from) {
        if (from < 0) return false;
        for (int at = from; at < from + LONG && at < text.length() && !DriverText.isSpace(text.charAt(at)); at++) {
            if (isOneOf(spaced(at + 1), "as")) return true;
        }
        return false;
    }
}
