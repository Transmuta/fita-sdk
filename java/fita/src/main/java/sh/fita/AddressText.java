package sh.fita;

/**
 * The password in a connection address written in a text: {@code scheme://user:password@host}. The user and the host
 * stay. The rule is in {@code contract/driver_text.json}, under {@code passwords_about}; what only JDBC writes is
 * besides it.
 */
final class AddressText {
    private AddressText() {}

    private static final String USER_END = "/?#@:";
    private static final String HOST_END = "/?#@";
    private static final String AFTER_PORT = "/?#,;)]}";
    private static final int SPACED = 100;
    private static final String PROPERTY = "password=";

    /** The password may have {@code /}, {@code :} and {@code @} in it, when the app did not encode it. */
    static String hidePasswords(String text) {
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
                // a password with a space in it, or no @ until the end of the address: no other one starts in it
                boolean spaced = isWithSpaces(text, start, sign);
                if (spaced) out.hide(start, sign);
                at = spaced ? sign : end;
                continue;
            }
            int last = sign;
            for (int more = find(text, last + 1, HOST_END); more < text.length() && text.charAt(more) == '@'; more = find(text, last + 1, HOST_END)) last = more;
            at = last;
            if (last > start) out.hide(start, last);
        }
        return out.end();
    }

    /**
     * The JDBC addresses that say the password in their own way: Oracle's ({@code jdbc:oracle:thin:user/password@db})
     * and those with properties after a semicolon, as SQL Server's ({@code jdbc:sqlserver://db;password=[redacted]}). The
     * rule of the parameters stops at an {@code &}, which here is part of the password.
     */
    static String hideJdbc(String text) {
        DriverText.Copy out = new DriverText.Copy(text);
        for (int i = text.indexOf("jdbc:"), at; i >= 0; i = text.indexOf("jdbc:", at)) {
            at = i + 5;
            if (text.startsWith("oracle:", at)) {
                int slash = find(text, at, "/@");
                int sign = find(text, slash, "@");
                if (sign > slash + 1 && sign < text.length() && text.charAt(slash) == '/' && text.charAt(sign) == '@') out.hide(slash + 1, sign);
                at = sign;
                continue;
            }
            for (int name = find(text, at, ";"); name < text.length() && text.charAt(name) == ';'; name = find(text, at, ";")) {
                at = name + 1;
                if (!text.regionMatches(true, at, PROPERTY, 0, PROPERTY.length())) continue;
                int value = at + PROPERTY.length();
                // {a;b c} may have anything in it
                int close = text.startsWith("{", value) ? text.indexOf('}', value) : -1;
                at = close >= 0 ? close + 1 : find(text, value, ";");
                if (at > value) out.hide(value, at);
            }
        }
        return out.end();
    }

    /** The first character from {@code from} on that ends an address, or is one of {@code marks}. */
    private static int find(String text, int from, String marks) {
        int at = from;
        while (at < text.length() && !isOutside(text.charAt(at)) && marks.indexOf(text.charAt(at)) < 0) at++;
        return at;
    }

    /** Only a wrong address has a space there: what goes up to an {@code @} near it, on the same line. */
    private static boolean isWithSpaces(String text, int from, int sign) {
        if (sign == from || sign > from + SPACED) return false;
        for (int i = from; i < sign; i++) if ("\n\"'`<>".indexOf(text.charAt(i)) >= 0) return false;
        return true;
    }

    private static boolean isOutside(char c) {
        return c == '"' || c == '\'' || c == '`' || c == '<' || c == '>' || DriverText.isSpace(c);
    }

    private static boolean isPort(String text, int from) {
        int at = from;
        while (at < text.length() && text.charAt(at) >= '0' && text.charAt(at) <= '9') at++;
        return at == text.length() || isOutside(text.charAt(at)) || AFTER_PORT.indexOf(text.charAt(at)) >= 0;
    }
}
