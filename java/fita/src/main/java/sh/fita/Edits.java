package sh.fita;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.function.Function;

/**
 * A rule that takes whole pieces out of a text, before the ones that look for a statement and for what a driver says
 * around it: a piece may have the very words that tell the others what the text is. an insert whose
 * value has the start of a command, read after the cut, has lost its error, and is no longer a statement.
 *
 * <p>So the others read the text twice, as it came and without the pieces, and only what both of them leave stays. It is
 * so for any rule, and none of them has to know the others.
 */
final class Edits {
    private Edits() {}

    /** A piece of a text and what goes in its place. */
    static final class Edit {
        final int from;
        final int to;
        final String instead;
        /** It is a document, whole: what starts inside it, as a sentence in one of its values, also ends inside it. */
        final boolean whole;

        Edit(int from, int to, String instead, boolean whole) {
            this.from = from;
            this.to = to;
            this.instead = instead;
            this.whole = whole;
        }
    }

    /** The rules that read a text after another one, which says whether it took any piece: it is not only the app's, then. */
    interface Others {
        String read(String text, boolean found);
    }

    /** A text as one of the readings had it, and what that reading left of it. */
    static final class Reading {
        final String text;
        final String left;

        Reading(String text, String left) {
            this.text = text;
            this.left = left;
        }
    }

    /** What the others leave of the text and of the text without the pieces that the rule takes. */
    static String keepBoth(String text, Function<String, List<Edit>> rule, Others others) {
        List<Edit> edits = rule.apply(text);
        if (edits.isEmpty()) return others.read(text, false);
        StringBuilder cut = new StringBuilder(text.length());
        // where each edit ends in the text without the pieces
        int[] ends = new int[edits.size()];
        int done = 0;
        for (int i = 0; i < ends.length; i++) {
            Edit edit = edits.get(i);
            cut.append(text, done, edit.from).append(edit.instead);
            ends[i] = cut.length();
            done = edit.to;
        }
        String without = cut.append(text, done, text.length()).toString();

        String read = others.read(text, true);
        String readWithout = others.read(without, true);
        if (read.equals(text)) return readWithout;
        List<int[]> spans = spansOf(text, read);
        List<int[]> spansWithout = spansOf(without, readWithout);
        if (spans == null || spansWithout == null) {
            String plain = plain(text);
            return plain == null ? Redact.REDACTED : keepBoth(plain, rule, others);
        }
        List<int[]> more = carried(spans, edits, ends);
        return areIn(more, spansWithout) ? readWithout : hide(without, spansWithout, more);
    }

    /** The text with {@code x} in the place of each character that {@code hidden} does not have, or the same one. */
    static String blankHidden(String text, String hidden) {
        List<int[]> spans = hidden.equals(text) ? null : spansOf(text, hidden);
        if (spans == null) return text;
        StringBuilder out = new StringBuilder(text);
        for (int[] span : spans) for (int i = span[0]; i < span[1]; i++) out.setCharAt(i, 'x');
        return out.toString();
    }

    /** What any of the readings hides. Each one read the text that came, or one as long as it, where some words are blank. */
    static String hideAny(String text, Function<String, List<Reading>> read) {
        List<int[]> all = new ArrayList<>();
        for (Reading reading : read.apply(text)) {
            List<int[]> spans = spansOf(reading.text, reading.left);
            if (spans == null) {
                String plain = plain(text);
                return plain == null ? Redact.REDACTED : hideAny(plain, read);
            }
            all.addAll(spans);
        }
        return hide(text, all, List.of());
    }

    /**
     * The log of a query goes out without its colours, and an error of the Postgres driver without its lines. {@code null}
     * when the text has none, or still has one: a colour inside another leaves a new one, and taking them out one by one
     * could take forever.
     */
    private static String plain(String text) {
        String plain = QueryLog.withoutColors(DriverText.withoutLines(text));
        return plain.equals(text) || !plain.equals(QueryLog.withoutColors(DriverText.withoutLines(plain))) ? null : plain;
    }

    /** Which pieces of the text are not in the other, where each one became the mark; {@code null} when it is another text. */
    private static List<int[]> spansOf(String text, String hidden) {
        List<int[]> spans = new ArrayList<>();
        int at = 0;
        int done = 0;
        for (int mark = hidden.indexOf(Redact.REDACTED); mark >= 0; mark = hidden.indexOf(Redact.REDACTED, done)) {
            String piece = hidden.substring(done, mark);
            int found = done > 0 ? text.indexOf(piece, at) : text.startsWith(piece) ? 0 : -1;
            if (found < 0) return null;
            if (done > 0) spans.add(new int[] {at, found});
            at = found + piece.length();
            done = mark + Redact.REDACTED.length();
        }
        int end = text.length() - (hidden.length() - done);
        if (end < at || !text.startsWith(hidden.substring(done), end) || (done == 0 && end > 0)) return null;
        if (done > 0) spans.add(new int[] {at, end});
        return spans;
    }

    /** The first reading's pieces, where they are in the text without the edits. What is inside an edit is already hidden. */
    private static List<int[]> carried(List<int[]> spans, List<Edit> edits, int[] ends) {
        List<int[]> more = new ArrayList<>();
        int next = 0;
        // how further on a place after the edits already seen is
        int by = 0;
        for (int[] span : spans) {
            int at = span[0];
            for (; next < ends.length && edits.get(next).from < span[1]; next++) {
                Edit edit = edits.get(next);
                if (edit.from > at) more.add(new int[] {at + by, edit.from + by});
                if (edit.to > span[1]) {
                    at = span[1];
                    break;
                }
                by = ends[next] - edit.to;
                at = edit.whole && span[0] >= edit.from && span[0] < edit.to ? span[1] : Math.max(at, edit.to);
            }
            if (span[1] > at) more.add(new int[] {at + by, span[1] + by});
        }
        return more;
    }

    private static boolean areIn(List<int[]> pieces, List<int[]> others) {
        int seen = 0;
        for (int[] piece : pieces) {
            while (seen < others.size() && others.get(seen)[1] < piece[1]) seen++;
            if (seen == others.size() || others.get(seen)[0] > piece[0]) return false;
        }
        return true;
    }

    private static String hide(String text, List<int[]> some, List<int[]> more) {
        List<int[]> all = new ArrayList<>(some);
        all.addAll(more);
        Collections.sort(all, (a, b) -> Integer.compare(a[0], b[0]));
        StringBuilder out = new StringBuilder(text.length());
        int end = 0;
        for (int[] span : all) {
            if (span[0] > end || (span[0] == 0 && end == 0)) out.append(text, end, span[0]).append(Redact.REDACTED);
            end = Math.max(end, span[1]);
        }
        return out.append(text, end, text.length()).toString();
    }
}
