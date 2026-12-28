package sh.fita.android;

/**
 * The password in a connection address written in a text: {@code postgres://shop:[redacted]@db/shop}. The user and the
 * host stay. The rule is in {@code contract/driver_text.json}, under {@code passwords_about}.
 */
final class AddressText {
    private AddressText() {}

    private static final String USER_END = "/?#@:";
    private static final String HOST_END = "/?#@";
    // how far a password with spaces goes
    private static final int SPACED = 100;
    private static final String AFTER_PORT = "/?#,;)]}";

    /** The password may have {@code /}, {@code :} and {@code @} in it, when the app did not encode it. */
    static String hidePasswords(String text) {
        if (text.indexOf('@') < 0) return text; // a password only comes before one
        DriverText.Copy out = new DriverText.Copy(text);
        int end = 0; // of the address, looked for once
        int sign = -1; // the next @, too
        for (int i = text.indexOf("://"), at; i >= 0; i = text.indexOf("://", at)) {
            at = i + 3;
            int colon = find(text, at, USER_END);
            // [::1] is a host, and what comes after a host is its port
            if (colon == text.length() || text.charAt(colon) != ':' || text.charAt(at) == '[' || isPort(text, colon + 1)) continue;
            int start = colon + 1;
            if (end < start) end = find(text, start, "");
            if (sign < start) sign = text.indexOf('@', start);
            if (sign < 0) break;
            if (sign >= end) {
                if (isNear(text, start, sign)) {
                    out.hide(start, sign);
                    at = sign;
                    continue;
                }
                // no @ until the end of the address: no other one starts in it with a password
                at = end;
                continue;
            }
            int last = sign;
            for (int more = find(text, last + 1, HOST_END); more < text.length() && text.charAt(more) == '@'; more = find(text, last + 1, HOST_END)) last = more;
            at = last;
            if (last > start) out.hide(start, last);
        }
        return out.end();
    }

    /** A password with a space, which only a wrong address has: the {@code @} is near, on the same line and unquoted. */
    private static boolean isNear(String text, int start, int sign) {
        if (sign == start || sign > start + SPACED) return false;
        for (int i = start; i < sign; i++) if (text.charAt(i) == '\n' || isQuote(text.charAt(i))) return false;
        return true;
    }

    /** The first character from {@code from} on that ends an address, or is one of {@code marks}. */
    private static int find(String text, int from, String marks) {
        int at = from;
        while (at < text.length() && !isOutside(text.charAt(at)) && marks.indexOf(text.charAt(at)) < 0) at++;
        return at;
    }

    private static boolean isOutside(char c) {
        return isQuote(c) || DriverText.isSpace(c);
    }

    private static boolean isQuote(char c) {
        return c == '"' || c == '\'' || c == '`' || c == '<' || c == '>';
    }

    private static boolean isPort(String text, int from) {
        int at = from;
        while (at < text.length() && text.charAt(at) >= '0' && text.charAt(at) <= '9') at++;
        return at == text.length() || isOutside(text.charAt(at)) || AFTER_PORT.indexOf(text.charAt(at)) >= 0;
    }
}
