package sh.fita.android;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/**
 * What any of many readings of a text hides ({@code contract/driver_text.json}, {@code readings_about}): each one on its
 * own, and one mark in the place of the pieces that touch.
 */
final class Readings {
    private final String text;
    private final List<int[]> pieces = new ArrayList<>(); // where each one starts and ends
    private boolean found = true;

    Readings(String text) {
        this.text = text;
    }

    /** What a reading {@code left} of {@code own}: the text, or one as long as it, where some words are blank. */
    void add(String own, String left) {
        if (left.equals(own) || !found) return;
        int at = 0;
        int from = 0;
        for (int mark = left.indexOf(Redact.REDACTED); mark >= 0; mark = left.indexOf(Redact.REDACTED, from)) {
            String kept = left.substring(from, mark);
            int place = from == 0 ? (own.startsWith(kept) ? 0 : -1) : own.indexOf(kept, at);
            if (place < 0) {
                found = false;
                return;
            }
            if (from > 0) pieces.add(new int[] {at, place});
            at = place + kept.length();
            from = mark + Redact.REDACTED.length();
        }
        int end = own.length() - (left.length() - from);
        found = from > 0 && end >= at && own.endsWith(left.substring(from));
        if (found) pieces.add(new int[] {at, end});
    }

    /** Is what every reading left in the text? One that also takes the colours out leaves another text. */
    boolean areFound() {
        return found;
    }

    /** The text, as long as it came, with an {@code x} in the place of each character a reading {@code hidden} of it hides. */
    static String blankHidden(String text, String hidden) {
        Readings one = new Readings(text);
        one.add(text, hidden);
        if (!one.found || one.pieces.isEmpty()) return text;
        StringBuilder out = new StringBuilder(text);
        for (int[] piece : one.pieces) for (int i = piece[0]; i < piece[1]; i++) out.setCharAt(i, 'x');
        return out.toString();
    }

    String end() {
        Collections.sort(pieces, (a, b) -> Integer.compare(a[0], b[0]));
        StringBuilder out = new StringBuilder(text.length());
        int end = 0;
        for (int[] piece : pieces) {
            if (piece[0] > end || (piece[0] == 0 && end == 0)) out.append(text, end, piece[0]).append(Redact.REDACTED);
            end = Math.max(end, piece[1]);
        }
        return out.append(text, end, text.length()).toString();
    }
}
