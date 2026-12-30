package sh.fita.android;

import java.util.Arrays;

/**
 * The secrets a text has under a name ({@code token=8S-4932-joRp}, {@code api_key: …}), seen whole. What hides the values
 * of a statement takes a number out of the middle of one, and what is left would no longer be known as one: it would go
 * out. Each character of a secret is covered before that, and the secret is hidden after it. The rule is in {@code
 * contract/redact.json}.
 */
final class WholeSecrets {
    /** What goes in the place of a value. */
    interface Cover {
        String of(String value);
    }

    /** What reads a text, and hides what it knows of it. */
    interface Reader {
        String read(String text);
    }

    private interface Check {
        /** {@code next} is what comes after the value, or -1. */
        boolean isOne(String value, int next);
    }

    // it stands for a character of a secret: a letter for whoever reads the text, and one that no text has
    private static final char FILL = '\ufdd0';
    // what a quote, a bracket, a comma or a space says of the text around it stays
    private static final String AROUND = "\"'`\\$()[]{}<>,;|*%?";
    private static final String AROUND_WORD = AROUND + ":=@&#";
    /** From this size on, a word with letters and digits is not prose; before a parenthesis, it names a function. */
    private static final int LONG = 16;

    private WholeSecrets() {}

    /** What {@code reader} leaves of a text, with each secret in it seen whole. */
    static String around(String text, Redact.Policy policy, Reader reader) {
        String tokens = Redact.hideTokens(text);
        String whole = tokens.contains("://") ? AddressText.hidePasswords(tokens) : tokens;
        String out = reader.read(whole);
        if (out.equals(whole)) return out;
        String filled = fill(whole, policy);
        return filled.equals(whole) ? out : emptied(Redact.hideSecrets(reader.read(filled), policy));
    }

    /** With every secret that has a number in it covered, so that nothing sees the number. */
    private static String fill(String text, Redact.Policy policy) {
        if (text.indexOf(':') < 0 && text.indexOf('=') < 0) return text;
        String out = Redact.hideParams(ObjectText.hide(text, policy, WholeSecrets::covered), policy, WholeSecrets::covered);
        return hideSpaced(out, policy, (value, next) -> !isNumber(value) && hasLooseNumber(value), value -> filled(value.length()));
    }

    /** The words of a value that have a number, or all of them when it is between quotes or brackets. */
    private static String covered(String value) {
        if (isNumber(value)) return value;
        int open = 0;
        while (open < value.length() && value.charAt(open) == '\\') open++;
        boolean closed = open < value.length() && ("\"'".indexOf(value.charAt(open)) >= 0 || (open == 0 && "[{".indexOf(value.charAt(0)) >= 0));
        StringBuilder out = new StringBuilder(value.length());
        for (int i = 0; i < value.length(); ) {
            int end = wordEnd(value, i, AROUND);
            if (end == i) {
                out.append(value.charAt(i++));
                continue;
            }
            String word = value.substring(i, end);
            out.append((closed && !word.equals("redacted")) || hasDigit(word) ? filled(word.length()) : word);
            i = end;
        }
        return out.toString();
    }

    /**
     * {@code api_key: 8S-4932-…}, {@code token = 8S-4932-…}: with a space there, the value may be prose or a column, and so
     * {@code check} says which one is a secret.
     */
    private static String hideSpaced(String text, Redact.Policy policy, Check check, Cover cover) {
        DriverText.Copy out = new DriverText.Copy(text);
        int from = 0;
        for (int i = 0; i < text.length(); i++) {
            char separator = text.charAt(i);
            if (separator != ':' && separator != '=') continue;
            int close = i;
            while (close > from && Space.is(text.charAt(close - 1))) close--;
            int name = close;
            while (name > from && ObjectText.isName(text.charAt(name - 1))) name--;
            // the first character after a value is what comes before a name, and not its beginning
            if (name == close || (name == from && from > 0)) continue;
            int start = i + 1;
            while (start < text.length() && Space.is(text.charAt(start))) start++;
            int end = wordEnd(text, start, AROUND_WORD);
            if (end == start || !check.isOne(text.substring(start, end), end < text.length() ? text.charAt(end) : -1)) continue;
            if (!policy.isSecretName(text.substring(name, close))) continue;
            out.put(start, end, cover.of(text.substring(start, end)));
            from = end;
            i = end - 1;
        }
        return out.end();
    }

    /** In any text, statement or not, the long ones under a secret name. */
    static String hideLong(String text, Redact.Policy policy) {
        return hideSpaced(text, policy, (value, next) -> value.length() >= LONG && next != '(' && hasDigit(value) && hasLetter(value), value -> Redact.REDACTED);
    }

    private static int wordEnd(String text, int from, String stops) {
        int end = from;
        while (end < text.length() && stops.indexOf(text.charAt(end)) < 0 && !DriverText.isSpace(text.charAt(end))) end++;
        return end;
    }

    private static String filled(int length) {
        char[] out = new char[length];
        Arrays.fill(out, FILL);
        return new String(out);
    }

    private static String emptied(String text) {
        DriverText.Copy out = new DriverText.Copy(text);
        for (int at = text.indexOf(FILL); at >= 0; at = text.indexOf(FILL, out.done())) {
            int end = at;
            while (end < text.length() && text.charAt(end) == FILL) end++;
            out.put(at, end, Redact.REDACTED);
        }
        return out.end();
    }

    /** {@code 5} or {@code 5.2}, which are values of the statement as much as of the field. */
    private static boolean isNumber(String text) {
        int dot = text.indexOf('.');
        return dot < 0 ? isDigits(text) : isDigits(text.substring(0, dot)) && isDigits(text.substring(dot + 1));
    }

    private static boolean isDigits(String text) {
        for (int i = 0; i < text.length(); i++) if (!DriverText.isDigit(text.charAt(i))) return false;
        return !text.isEmpty();
    }

    private static boolean hasDigit(String text) {
        for (int i = 0; i < text.length(); i++) if (DriverText.isDigit(text.charAt(i))) return true;
        return false;
    }

    private static boolean hasLetter(String text) {
        for (int i = 0; i < text.length(); i++) if (((text.charAt(i) | 0x20) >= 'a' && (text.charAt(i) | 0x20) <= 'z')) return true;
        return false;
    }

    /** A number that is not the end of a name ({@code t1.token}): in a statement, it is hidden. */
    private static boolean hasLooseNumber(String text) {
        for (int i = 0; i < text.length(); i++) {
            if (!DriverText.isDigit(text.charAt(i))) continue;
            if (i == 0 || !(StatementWords.isWordChar(text.charAt(i - 1)) || text.charAt(i - 1) == '.')) return true;
        }
        return false;
    }
}
