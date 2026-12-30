package sh.fita.android;

import java.util.Arrays;
import java.util.HashSet;
import java.util.Locale;
import java.util.Set;

/**
 * {@code selct 'ana'}: a database repeats it, and the ORM logs it, only where something else says that it is a query.
 */
final class MisspeltVerb {
    private MisspeltVerb() {}

    private static final String[] VERBS = {"select", "insert", "update", "delete"};
    // one letter away from them too, and words of an app: updated 5 users
    private static final Set<String> WORDS = new HashSet<>(Arrays.asList(
            "elect", "invert", "inset", "selects", "selectd", "selectr", "inserts", "insertd", "insertr",
            "updates", "updated", "updater", "deletes", "deleted", "deleter"));
    private static final int BLANKS = 20;

    /** Is one at {@code from}, after its spaces and with one after it? */
    static boolean is(String text, int from) {
        int start = from;
        while (start < text.length() && start < from + BLANKS && DriverText.isSpace(text.charAt(start))) start++;
        int end = start;
        while (end < text.length() && end < start + 8 && isLetter(text.charAt(end))) end++;
        if (end - start < 5 || end - start > 7 || end == text.length() || !DriverText.isSpace(text.charAt(end))) return false;
        String word = text.substring(start, end).toLowerCase(Locale.ROOT);
        if (WORDS.contains(word)) return false;
        for (String verb : VERBS) if (isNear(word, verb)) return true;
        return false;
    }

    private static boolean isLetter(char c) {
        return c != '_' && DriverText.isLetter(c);
    }

    /** Is it the verb with one letter missing, added or changed, or with two neighbours swapped? */
    private static boolean isNear(String word, String verb) {
        if (word.equals(verb)) return false;
        int i = 0;
        while (i < word.length() && i < verb.length() && word.charAt(i) == verb.charAt(i)) i++;
        if (word.length() < verb.length()) return word.substring(i).equals(verb.substring(i + 1));
        if (word.length() > verb.length()) return word.substring(i + 1).equals(verb.substring(i));
        if (word.substring(i + 1).equals(verb.substring(i + 1))) return true;
        return word.charAt(i) == verb.charAt(i + 1) && word.charAt(i + 1) == verb.charAt(i) && word.substring(i + 2).equals(verb.substring(i + 2));
    }
}
