package sh.fita.android;

/**
 * An object the app turned into text before sending: the {@code toString} of a map ({@code {password=x}}), of a
 * Kotlin data class ({@code User(password=x, id=7)}) or of a {@code Bundle} ({@code Bundle[{password=x}]}), a
 * JSON in the message, the dump another language wrote.
 *
 * <p>The field name is there, in the middle of the text, and the value is hidden by the same rule as fields
 * ({@link Redact.Policy#isSecret}). The rule is the one in {@code contract/redact.json}, under
 * {@code objects_about}. It is a single forward pass, with no regular expression: the cost is linear on a text
 * that comes from outside.
 */
final class ObjectText {
    // where a bare value ends, when nothing says that it is one word
    private static final String PHRASE = ",}])\r\n";

    private final String text;
    private final Redact.Policy policy;

    // the value of the field findValue found: where it starts, and what ends it when it is unquoted
    private int value;
    private String stop;
    // the next separators, looked for once
    private int colon = -1;
    private int equals = -1;

    private ObjectText(String text, Redact.Policy policy) {
        this.text = text;
        this.policy = policy;
    }

    /** The text with the value of each field with a secret name hidden, or with what {@code cover} makes of it. */
    static String hide(String text, Redact.Policy policy, WholeSecrets.Cover cover) {
        return new ObjectText(text, policy).hide(cover);
    }

    // what MongoDB says of a document that does not pass the collection's validation: the value it had
    static final String FAILING = "failingDocumentId";
    static final String CONSIDERED = "consideredValue";
    // the spaces around the separator
    private static final int BLANKS = 20;

    /** Is this field, or the one of an object, what MongoDB put there? */
    static boolean isConsidered(String name) {
        return name.equals(FAILING) || name.equals(CONSIDERED) || name.equals(CONSIDERED + "s");
    }

    /** The text without the values of those fields, whatever they are. */
    static String hideConsidered(String text) {
        return hideConsidered(text, 0);
    }

    /** The same, only of the ones that start before the last {@code rest} characters. */
    static String hideConsidered(String text, int rest) {
        if (!text.contains(FAILING) && !text.contains(CONSIDERED)) return text;
        DriverText.Seeker s = new DriverText.Seeker(text);
        ObjectText object = new ObjectText(text, null);
        object.stop = PHRASE;
        DriverText.Copy out = new DriverText.Copy(text);
        int at = 0;
        while (true) {
            int failing = s.seek(FAILING, at);
            int considered = s.seek(CONSIDERED, at);
            if (failing == considered) return out.end(); // neither of them
            at = failing < considered ? failing + FAILING.length() : considered + CONSIDERED.length();
            if (considered < failing && text.startsWith("s", at)) at++;
            int quote = object.quoteAt(at);
            int value = blanksEnd(text, quote < 0 ? at : quote + 1);
            if (text.startsWith("=>", value)) value += 2;
            else if (object.is(value, ":=")) value++;
            else continue;
            object.value = blanksEnd(text, value);
            if (object.value > text.length() - rest) return out.end();
            at = object.value;
            int end = object.endOfValue(object.quoteAt(at));
            if (end == at) continue;
            out.hide(at, end < 0 ? text.length() : end);
            at = end < 0 ? text.length() : end;
        }
    }

    private static int blanksEnd(String text, int from) {
        int at = from;
        while (at < text.length() && at < from + BLANKS && DriverText.isSpace(text.charAt(at))) at++;
        return at;
    }

    private String hide(WholeSecrets.Cover cover) {
        StringBuilder out = null;
        int from = 0;
        int i = 0;
        for (int separator = nextSeparator(0); separator < text.length(); separator = nextSeparator(i)) {
            // from the separator back, and not from each word on: almost no word of a text is a field
            int start = nameBefore(separator, i);
            i = start;
            while (isName(text.charAt(i))) i++;
            if (i == start) {
                i = separator + 1;
                continue;
            }
            // the name last: it costs the most
            if (!findValue(start, i) || !policy.isSecretName(text.substring(start, i))) continue;
            int quote = quoteAt(value);
            String mark = quote < 0 ? "" : text.substring(value, quote + 1);
            int end = endOfValue(quote);
            if (end == value) continue;
            // bare, it may be what cannot be a secret: true, or a count of tokens
            if (quote < 0 && end > 0 && !policy.isSecret(text.substring(start, i), Redact.bareValue(text.substring(value, end)))) continue;
            if (out == null) out = new StringBuilder(text.length());
            out.append(text, from, value);
            from = i = end > 0 ? end : text.length();
            if (cover != null) out.append(cover.of(text.substring(value, i)));
            // without the closing quote, the text was cut in the middle of the value
            else out.append(mark).append(Redact.REDACTED).append(end > 0 ? mark : "");
        }
        return out == null ? text : out.append(text, from, text.length()).toString();
    }

    /** The next colon or equals sign from {@code from} on, or the end of the text. */
    private int nextSeparator(int from) {
        if (colon < from) colon = indexOf(':', from);
        if (equals < from) equals = indexOf('=', from);
        return Math.min(colon, equals);
    }

    private int indexOf(char c, int from) {
        int at = text.indexOf(c, from);
        return at < 0 ? text.length() : at;
    }

    /**
     * Where the name before {@code separator} starts, from {@code from} on. Between the two there may be the quote or
     * the bracket that closes it, and spaces. With no name there, what is at that place is not one either.
     */
    private int nameBefore(int separator, int from) {
        int at = separator;
        while (at > from && Space.is(text.charAt(at - 1))) at--;
        if (at > from && "\"']".indexOf(text.charAt(at - 1)) >= 0) {
            at--;
            while (at > from && text.charAt(at - 1) == '\\') at--;
        }
        while (at > from && isName(text.charAt(at - 1))) at--;
        return at;
    }

    /**
     * Finds the value of the field whose name goes from {@code start} to {@code end}. {@code false} when the
     * word is not a field name: this is what tells an object from prose ("the token: expired yesterday").
     */
    private boolean findValue(int start, int end) {
        char before = start > 0 ? text.charAt(start - 1) : '\0';
        int quote = quoteAt(end);
        boolean quoted = quote >= 0 && before == text.charAt(quote);
        boolean bracket = before == '[' && is(end, "]"); // PHP's [name] =>
        int at = skipSpaces(quoted ? quote + 1 : bracket ? end + 1 : end);
        boolean isColon = false;
        if (text.startsWith("=>", at)) {
            at += 2;
        } else if (is(at, ":=") && !bracket) {
            isColon = text.charAt(at) == ':';
            at++;
        } else {
            return false;
        }
        // Token::new is a code name, and token == x, a comparison
        if (is(at, ":=")) return false;
        value = skipSpaces(at);
        if (value == text.length()) return false;
        if (bracket) {
            stop = "\r\n";
            return true;
        }
        // name:value with no space is how Go writes a map; name://, a URL. An unusual space may be part of the value
        boolean glued = isColon && !is(at, " ") && !text.startsWith("//", value);
        stop = quoted || glued ? ",}] \r\n" : PHRASE;
        return quoted || glued || opensField(before) || (Space.is(before) && start >= 2 && opensField(text.charAt(start - 2)))
                || quoteAt(value) >= 0;
    }

    /** Where the value ends; {@code quote} is the quote that opens it, or -1. Open and without a closing quote, -1. */
    private int endOfValue(int quote) {
        if (quote >= 0) return closingQuote(text, value, quote);
        if (is(value, "{[")) return closingBracket(text, value);
        int end = value;
        while (end < text.length() && stop.indexOf(text.charAt(end)) < 0) end++;
        while (end > value && text.charAt(end - 1) == ' ') end--;
        return end;
    }

    static boolean isName(char c) {
        return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_';
    }

    // what comes before a field name
    private static boolean opensField(char c) {
        return c == '{' || c == '[' || c == '(' || c == ',';
    }

    // is the character at i one of these?
    private boolean is(int i, String any) {
        return i < text.length() && any.indexOf(text.charAt(i)) >= 0;
    }

    private int skipSpaces(int from) {
        int i = from;
        while (i < text.length() && Space.is(text.charAt(i))) i++;
        return i;
    }

    private static int skip(String text, int i, char c) {
        while (i < text.length() && text.charAt(i) == c) i++;
        return i;
    }

    private int quoteAt(int i) {
        return quoteAt(text, i);
    }

    /** Where the quote starting at {@code i} is, after the backslashes of a JSON inside another, or -1. */
    static int quoteAt(String text, int i) {
        int at = skip(text, i, '\\');
        return at < text.length() && (text.charAt(at) == '"' || text.charAt(at) == '\'') ? at : -1;
    }

    /**
     * After the quote that closes the one at {@code quote} (with its backslashes, from {@code start}): the same
     * one, with the same number of backslashes before it. -1 without it.
     */
    static int closingQuote(String text, int start, int quote) {
        int from = quote + 1;
        while (true) {
            int i = text.indexOf(text.charAt(quote), from);
            if (i < 0) return -1;
            int first = i;
            while (first > from && text.charAt(first - 1) == '\\') first--;
            if (i - first == quote - start) return i + 1;
            from = i + 1;
        }
    }

    /**
     * After the end of the list or object that starts at {@code start}, not counting what is inside quotes;
     * without one, the end of the text.
     */
    static int closingBracket(String text, int start) {
        int depth = 0;
        int i = start;
        while (i < text.length()) {
            char c = text.charAt(i);
            if (c == '"' || c == '\'' || c == '\\') {
                int quote = quoteAt(text, i);
                // backslashes without a quote: skip them all at once, or each one would read the remaining ones again
                i = quote < 0 ? skip(text, i, '\\') : closingQuote(text, i, quote);
                if (i < 0) return text.length();
                continue;
            }
            if (c == '{' || c == '[') depth++;
            else if ((c == '}' || c == ']') && --depth == 0) return i + 1;
            i++;
        }
        return text.length();
    }
}
