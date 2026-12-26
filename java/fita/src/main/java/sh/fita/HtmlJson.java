package sh.fita;

import java.util.Collections;
import java.util.IdentityHashMap;
import java.util.Map;
import java.util.Set;

/**
 * JSON that can go inside the page's HTML, in a {@code <script>} or in an attribute: {@code <}, {@code >} and
 * {@code &} become their escapes, so nothing in a value (a flag's is written in Fita, not in the app) can close the tag
 * or open a comment, and U+2028 and U+2029, which end a line in older JavaScript, too. It reads back as the same value.
 */
final class HtmlJson {
    private HtmlJson() {}

    /** What cannot be written becomes {@code null}. */
    static String of(Object value) {
        String json;
        try {
            if (circular(value, Collections.newSetFromMap(new IdentityHashMap<>()))) return "null";
            json = Json.write(value);
        } catch (Throwable e) {
            return "null";
        }
        StringBuilder out = new StringBuilder(json.length() + 16);
        for (int i = 0; i < json.length(); i++) {
            char c = json.charAt(i);
            if (c == '<' || c == '>' || c == '&' || c == '\u2028' || c == '\u2029') out.append(String.format("\\u%04x", (int) c));
            else out.append(c);
        }
        return out.toString();
    }

    private static boolean circular(Object value, Set<Object> around) {
        Iterable<?> inside = value instanceof Map ? ((Map<?, ?>) value).values() : value instanceof Iterable ? (Iterable<?>) value : null;
        if (inside == null) return false;
        if (!around.add(value)) return true;
        for (Object item : inside) if (circular(item, around)) return true;
        around.remove(value);
        return false;
    }
}
