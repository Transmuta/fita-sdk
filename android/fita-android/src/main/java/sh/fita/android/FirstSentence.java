package sh.fita.android;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/**
 * What comes first in a text is what the text is. Whoever fills in a form chooses the value a database repeats, and may
 * write a query in it: one that starts after a sentence of {@link DriverText} waits for that sentence to be read.
 */
final class FirstSentence {
    /** How many characters, at the end of the text, wait: from the first query after a sentence on. */
    private int rest;

    int rest() {
        return rest;
    }

    /** The sentences of one text, which is read forward. */
    final class In {
        private final String text;
        private String[] starts;
        private int[] places;
        private int address;
        private int next = -1;

        In(String text) {
            this.text = text;
        }

        /** Does one start from {@code from} on and before {@code to}, where a query would start? */
        boolean isBetween(int from, int to) {
            if (next < from) next = next(from);
            if (next >= to) return false;
            rest = Math.max(rest, text.length() - to);
            return true;
        }

        private int next(int from) {
            if (starts == null) look(); // most texts have no query, and do not need it
            int first = address < from ? text.length() : address;
            for (int i = 0; i < starts.length; i++) {
                if (places[i] < from) places[i] = placeOf(starts[i], from);
                first = Math.min(first, places[i]);
            }
            return first;
        }

        private void look() {
            List<String> present = new ArrayList<>();
            for (String start : DriverText.STARTS) if (text.contains(start)) present.add(start);
            starts = present.toArray(new String[0]);
            places = new int[starts.length];
            Arrays.fill(places, -1);
            // in this one the value comes before: from the start of its line
            address = text.indexOf(NotAddress.SAID);
            address = address < 0 ? text.length() : text.lastIndexOf('\n', address) + 1;
        }

        private int placeOf(String start, int from) {
            int at = text.indexOf(start, from);
            return at < 0 ? text.length() : at;
        }
    }
}
