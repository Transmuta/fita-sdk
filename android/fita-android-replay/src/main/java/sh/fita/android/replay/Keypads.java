package sh.fita.android.replay;

import java.util.ArrayList;
import java.util.List;

/**
 * The keypads an app draws by itself (for a PIN, for an amount). Where the finger goes down on one tells what was typed, so
 * a touch there does not go, and the keys are all of the same grey, also the one being pressed.
 */
final class Keypads {
    /** Something that can be touched, and may be a key. */
    static final class Key {
        /** Its text is a single character. */
        static final int ONE = 0;
        /** It has no text at all: a drawing, maybe of a digit. */
        static final int NONE = 1;
        /** It has a text, which is no key. */
        static final int MORE = 2;

        final Area area;
        final int label;

        Key(Area area, int label) {
            this.area = area;
            this.label = label;
        }
    }

    private static final int ENOUGH = 6;
    private static final int GRID = 9;

    private Keypads() {}

    /** What a key with this text is. Like the ones of a phone, {@code 2} with {@code ABC} below counts as a single one. */
    static int label(CharSequence text) {
        int length = text == null ? 0 : text.length();
        int from = 0;
        while (from < length && text.charAt(from) <= ' ') from++;
        if (from == length) return Key.NONE;
        int end = from + Character.charCount(Character.codePointAt(text, from));
        if (end >= length || text.charAt(end) <= ' ') return isShort(text, end) ? Key.ONE : Key.MORE;
        return Key.MORE;
    }

    private static boolean isShort(CharSequence text, int from) {
        int letters = 0;
        for (int i = from; i < text.length(); i++) if (text.charAt(i) > ' ') letters++;
        return letters <= 4;
    }

    /** The places of the keypads among {@code keys}. */
    static List<Area> find(List<Key> keys) {
        List<Area> found = new ArrayList<>();
        List<Key> ones = new ArrayList<>();
        for (Key k : keys) if (k.label == Key.ONE) ones.add(k);
        // no single character is touched without being hidden, even one alone
        if (ones.size() < ENOUGH) for (Key k : ones) found.add(k.area);
        else found.add(around(ones, keys));
        List<Key> drawn = new ArrayList<>();
        for (Key k : keys) if (k.label != Key.MORE) drawn.add(k);
        for (int i = 0; i < drawn.size(); i++) {
            List<Key> same = new ArrayList<>();
            for (Key k : drawn) if (isLike(drawn.get(i).area, k.area)) same.add(k);
            if (same.size() >= GRID && isGrid(same)) {
                found.add(around(same, keys));
                break;
            }
        }
        return found;
    }

    // with the delete and the confirm keys, which are beside the others and have no digit
    private static Area around(List<Key> pad, List<Key> all) {
        Area whole = pad.get(0).area;
        for (Key k : pad) whole = whole.with(k.area);
        int near = Math.min(pad.get(0).area.width(), pad.get(0).area.height()) / 2;
        Area reach = whole.wider(near);
        Area out = whole;
        for (Key k : all) if (k.area.touches(reach) && isSmall(k.area, pad.get(0).area)) out = out.with(k.area);
        return out;
    }

    private static boolean isSmall(Area a, Area key) {
        return a.height() <= key.height() * 2 && a.width() <= key.width() * 3;
    }

    private static boolean isLike(Area a, Area b) {
        return Math.abs(a.width() - b.width()) * 6 <= a.width() && Math.abs(a.height() - b.height()) * 6 <= a.height();
    }

    // at least three rows and three columns
    private static boolean isGrid(List<Key> keys) {
        int width = keys.get(0).area.width();
        int height = keys.get(0).area.height();
        List<Integer> columns = new ArrayList<>();
        List<Integer> rows = new ArrayList<>();
        for (Key k : keys) {
            put(columns, k.area.left, width / 2);
            put(rows, k.area.top, height / 2);
        }
        return columns.size() >= 3 && columns.size() <= 6 && rows.size() >= 3 && columns.size() * rows.size() <= keys.size() * 2;
    }

    private static void put(List<Integer> places, int at, int near) {
        for (int p : places) if (Math.abs(p - at) <= near) return;
        places.add(at);
    }
}
