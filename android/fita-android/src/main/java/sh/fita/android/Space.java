package sh.fita.android;

/**
 * A space inside a line: the ones of the keyboard, and the ones a text gets from a page, a document or a phone ({@code
 * contract/redact.json}, {@code v2.spaces}). One by one, and not the {@code \s} of a {@code Pattern}: it is not the same
 * in Java and in each version of Android. With the line breaks, it is {@link DriverText#isSpace}.
 */
final class Space {
    private Space() {}

    /** For a {@code Pattern}. */
    static final String CLASS = "[ \\t\\u000b\\f\\u0085\\u00a0\\u1680\\u2000-\\u200a\\u2028\\u2029\\u202f\\u205f\\u3000\\ufeff]";

    static boolean is(char c) {
        return c != '\n' && c != '\r' && DriverText.isSpace(c);
    }
}
