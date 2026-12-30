package sh.fita.android;

/**
 * A search in one text, which only goes forward: what was found further on is not looked for again, so that a text with
 * the same beginning thousands of times is read once.
 */
final class Ahead {
    /** The first one from a place on, or the end of the text. Java's {@code IntUnaryOperator} is only on Android from API 24 on. */
    interface Search {
        int next(int from);
    }

    private final Search search;
    private int at = -1;

    Ahead(Search search) {
        this.search = search;
    }

    int next(int from) {
        if (at < from) at = search.next(from);
        return at;
    }
}
