package sh.fita;

import java.util.function.BiPredicate;
import java.util.function.UnaryOperator;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * The secrets of a text, seen whole before anything reads the text as a statement. What hides the values of a statement
 * takes a number out of the middle of a secret ({@code token=8S-4932-joRp}), and what is left would no longer be known
 * as one: it would go out.
 */
final class Secrets {
    private Secrets() {}

    // the colour of a terminal, also written out, which a logger puts around a word
    private static final String COLOUR = "(?:\\u001b|\\\\u001b|\\\\x1b|\\\\e|\\\\033)\\[[0-9;]{0,20}m";
    // "Bearer <token>": 8 token characters or more. What is only letters, and short, is a word ("Bearer
    // authentication failed"), and stays.
    private static final Pattern BEARER = Pattern.compile(
            "(?:(?<![A-Za-z0-9])|" + COLOUR + ")bearer(?:" + COLOUR + ")?[" + Redact.SPACES + "]++(?:" + COLOUR + ")?([A-Za-z0-9._~+/=-]{8,}+)",
            Pattern.CASE_INSENSITIVE);
    private static final Pattern WORD = Pattern.compile("[A-Za-z]{1,19}\\.?");
    // A bare JWT. What comes before it cannot be from its alphabet: without this, a repeated "eyJ" would restart
    // the search every three letters.
    private static final Pattern JWT = Pattern.compile(
            "(?:(?<![A-Za-z0-9_-])|" + COLOUR + ")(eyJ[A-Za-z0-9_-]++\\.eyJ[A-Za-z0-9_-]++\\.[A-Za-z0-9_-]*+)");

    /** The text without its tokens, which no option releases. */
    static String hideTokens(String text) {
        String out = Redact.hide(text, BEARER, 1, token -> !WORD.matcher(token).matches());
        return out.contains("eyJ") ? Redact.hide(out, JWT, 1, token -> true) : out;
    }

    // It stands for a character of a secret: a letter for whoever reads the text, and one that no text has.
    private static final char FILL = '\ufdd0';
    private static final Pattern FILLED = Pattern.compile(FILL + "++");
    private static final Pattern NUMBER = Pattern.compile("[0-9]++(?:\\.[0-9]++)?");

    /**
     * What {@code read} leaves of a text, with each secret in it seen whole, and {@code mark} in its place. In the query of
     * a span the mark is {@code ?}, and what else the redaction hides comes after.
     */
    static String around(String text, Redact.Policy policy, String mark, UnaryOperator<String> read) {
        String whole = DriverText.hidePasswords(hideTokens(text));
        String out = read.apply(whole);
        String filled = out.equals(whole) ? whole : fillAll(whole, policy);
        if (filled.equals(whole)) return out;
        String hidden = read.apply(filled);
        if (mark.equals(Redact.REDACTED)) hidden = Redact.hideSecrets(hidden, policy);
        return FILLED.matcher(hidden).replaceAll(Matcher.quoteReplacement(mark));
    }

    /** The same, with {@code [redacted]}. */
    static String around(String text, Redact.Policy policy, UnaryOperator<String> read) {
        return around(text, policy, Redact.REDACTED, read);
    }

    /** The text with every secret that has a number in it filled, so that nothing sees the number. */
    private static String fillAll(String text, Redact.Policy policy) {
        if (!hasSign(text)) return text;
        String out = Redact.hideParams(ObjectText.hide(text, policy, Secrets::fill), policy, Secrets::fill);
        return hideSpaced(out, policy, (value, next) -> losesNumber(value), value -> filled(value.length()));
    }

    static boolean hasSign(String text) {
        return text.indexOf(':') >= 0 || text.indexOf('=') >= 0;
    }

    private static String filled(int length) {
        return String.valueOf(FILL).repeat(length);
    }

    /**
     * The value of a secret, filled. What a quote, a bracket, a comma or a space says of the text around it stays. What is
     * between quotes or brackets is all of it the secret's; with none, a word may be the statement's.
     */
    private static String fill(String value) {
        if (NUMBER.matcher(value).matches()) return value;
        int first = 0;
        while (first < value.length() && value.charAt(first) == '\\') first++;
        boolean closed = first < value.length() && "\"'[{".indexOf(value.charAt(first)) >= 0;
        StringBuilder out = new StringBuilder(value.length());
        for (int i = 0; i < value.length(); ) {
            int start = i;
            while (i < value.length() && !endsPiece(value.charAt(i))) i++;
            String piece = value.substring(start, i);
            boolean secret = (closed && !piece.equals("redacted")) || Redact.hasDigit(piece);
            out.append(secret ? filled(piece.length()) : piece);
            if (i < value.length()) out.append(value.charAt(i++));
        }
        return out.toString();
    }

    private static boolean endsPiece(char c) {
        return "\"'`\\$()[]{}<>,;|*%?".indexOf(c) >= 0 || DriverText.isSpace(c);
    }

    // a number in it that is not the end of a name (t1.token): in a statement, it is hidden
    private static boolean losesNumber(String value) {
        if (NUMBER.matcher(value).matches()) return false;
        for (int i = 0; i < value.length(); i++) {
            if (!DriverText.isDigit(value.charAt(i))) continue;
            if (i == 0) return true;
            char before = value.charAt(i - 1);
            if (before != '.' && (before == '-' || !ObjectText.isName(before))) return true;
        }
        return false;
    }

    // from this size on, a word with letters and digits is not prose; before a parenthesis, it is the name of a function
    private static final int MIN_WORD = 16;

    /** Is this value of a field with a secret name, after a space, a secret, and not a word of a sentence? */
    static boolean isLongWord(String value, Character next) {
        return value.length() >= MIN_WORD && next != '(' && Redact.hasDigit(value) && value.chars().anyMatch(c -> (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'));
    }

    /**
     * The text with the values {@code isOne} accepts, among those of a secret name and one word, covered:
     * {@code api_key: 8S-4932} and {@code token = 8S-4932}. With a space there, the value may be prose or a column.
     */
    static String hideSpaced(String text, Redact.Policy policy, BiPredicate<String, Character> isOne, UnaryOperator<String> cover) {
        StringBuilder out = null;
        int from = 0;
        int i = 0;
        while (i < text.length()) {
            int name = i;
            while (i < text.length() && ObjectText.isName(text.charAt(i))) i++;
            if (i == name) {
                i++;
                continue;
            }
            int sign = skipSpaces(text, i);
            if (sign == text.length() || (text.charAt(sign) != ':' && text.charAt(sign) != '=')) continue;
            int start = skipSpaces(text, sign + 1);
            int end = start;
            while (end < text.length() && !endsPiece(text.charAt(end)) && ":=@&#".indexOf(text.charAt(end)) < 0) end++;
            String value = text.substring(start, end);
            // the value may be the next name
            if (value.isEmpty() || !isOne.test(value, end < text.length() ? text.charAt(end) : '\0') || !policy.isSecretName(text.substring(name, i))) continue;
            if (out == null) out = new StringBuilder(text.length());
            out.append(text, from, start).append(cover.apply(value));
            from = i = end;
        }
        return out == null ? text : out.append(text, from, text.length()).toString();
    }

    private static int skipSpaces(String text, int i) {
        int at = i;
        while (at < text.length() && ObjectText.isSpace(text.charAt(at))) at++;
        return at;
    }
}
