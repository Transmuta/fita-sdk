package sh.fita;

/** The text that leaves: always valid Unicode ({@code contract/text.json}), and always read without throwing. */
final class Text {
    private Text() {}

    /**
     * The start of the text, up to {@code max} positions, without leaving half a character at the end: Java stores
     * an emoji in two, and a cut in the middle of it removes the whole emoji.
     */
    static String cut(String s, int max) {
        if (s.length() <= max) return s;
        return s.substring(0, Character.isHighSurrogate(s.charAt(max - 1)) ? max - 1 : max);
    }

    /**
     * The {@code toString} of an app object, which may throw or return {@code null}: then it is the class name
     * ({@code <Order>}).
     */
    static String of(Object v) {
        try {
            String s = String.valueOf(v);
            if (s != null) return s;
        } catch (Throwable e) {
            // the class name will do
        }
        return "<" + v.getClass().getSimpleName() + ">";
    }
}
