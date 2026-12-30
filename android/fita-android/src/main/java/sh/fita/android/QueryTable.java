package sh.fita.android;

/**
 * The first table of a query, by how its name is written: between backticks, what is between double quotes is a text, in
 * any database ({@code contract/driver_text.json}, {@code statements_about}).
 */
final class QueryTable {
    private static final String[] BEFORE = {"from", "into", "update", "join", "table"};

    private final StatementWords words;
    private final Ahead tables = new Ahead(this::nextWord);

    QueryTable(String text) {
        words = new StatementWords(text);
    }

    /** What comes before the name, a quote or something else, of the first table between the two; 0 without one. */
    char openerOf(int from, int to) {
        int at = tables.next(from);
        if (at >= to) return '\0';
        return words.isUpdated(words.word(at, "update"), end -> openerAt(end) == '`') ? '`' : openerAt(after(at));
    }

    private char openerAt(int end) {
        int name = words.gap(end);
        char c = words.charAt(name);
        return c == '\\' ? words.charAt(name + 1) : c;
    }

    private int nextWord(int from) {
        int at = from;
        while (at < words.text.length() && !isWord(at)) at++;
        return at;
    }

    private boolean isWord(int at) {
        return "fiujt".indexOf(words.lower(at)) >= 0 && (at == 0 || !StatementWords.isWordChar(words.charAt(at - 1))) && words.space(after(at)) > 0;
    }

    private int after(int at) {
        int end = -1;
        for (String word : BEFORE) end = Math.max(end, words.word(at, word));
        return end;
    }
}
