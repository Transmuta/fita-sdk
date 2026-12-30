package sh.fita.android;

/** Python's {@code 'ana' does not appear to be an IPv4 or IPv6 interface}, where the value comes before the sentence. */
final class NotAddress {
    private NotAddress() {}

    static final String SAID = " does not appear to be an IPv4 or IPv6 ";
    // asyncpg's has the value twice, and a sentence of its own
    private static final String ARGUMENT = "invalid input for query argument $";

    /** The values that start before the last {@code rest} characters. */
    static String hide(String text, int rest) {
        DriverText.Copy out = new DriverText.Copy(text);
        int from = 0;
        for (int said = text.indexOf(SAID); said >= 0; said = text.indexOf(SAID, from)) {
            int line = said;
            while (line > from && text.charAt(line - 1) != '\n') line--;
            from = said + SAID.length();
            if (text.substring(line, said).contains(ARGUMENT)) continue;
            int start = said;
            while (start > line && DriverText.isDigit(text.charAt(start - 1))) start--;
            int end = start < said ? said : said - 1;
            if (start == said) start = quoted(text, line, end, rest > 0 ? text.length() - rest : text.length());
            if (start < 0) continue;
            out.hide(start, end);
        }
        return out.end();
    }

    /** After the first quote of the line that opens a value and is like the one at {@code close}: it may have others inside. */
    private static int quoted(String text, int line, int close, int limit) {
        int last = line - 2; // a quote that opens a value is not what comes before another
        for (int at = line; at < close - 1; at++) {
            char c = text.charAt(at);
            if (c != '\'' && c != '"') continue;
            int before = at > line && text.charAt(at - 1) == 'b' ? at - 1 : at;
            if (before > 0 && (before - 1 == last || StatementWords.isWordChar(text.charAt(before - 1)))) continue;
            last = at;
            if (at + 1 > limit) return -1;
            if (c == text.charAt(close)) return at + 1;
        }
        return -1;
    }
}
