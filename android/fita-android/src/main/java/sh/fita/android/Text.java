package sh.fita.android;

import java.util.LinkedHashMap;
import java.util.Map;

/**
 * What belongs to the app becoming text and fields: always read without throwing, and cut without splitting a
 * character.
 */
final class Text {
    private Text() {}

    // well above the 200 fields redaction lets through: it is only so that an endless map does not stop the app
    private static final int MAX_FIELDS = 10_000;

    /** The start of the text, up to {@code max} characters (and not UTF-16 units: an emoji counts as one). */
    static String cut(String s, int max) {
        if (s.codePointCount(0, s.length()) <= max) return s;
        return s.substring(0, s.offsetByCodePoints(0, max));
    }

    /**
     * The {@code toString} of an app object, which may throw or return {@code null}: then it is the class name
     * ({@code <Order>}).
     */
    static String of(Object v) {
        try {
            String s = String.valueOf(v);
            if (s != null) return s;
        } catch (Throwable e) {
            // the class name will do
        }
        return "<" + v.getClass().getSimpleName() + ">";
    }

    /**
     * A copy of the fields the app passed, never null. The map belongs to the app, and may break in the middle
     * of the read (another thread changed it, for example): what could be read goes, and the call is not lost.
     */
    static Map<String, Object> fields(Map<?, ?> fields) {
        Map<String, Object> out = new LinkedHashMap<>();
        if (fields == null) return out;
        try {
            int n = 0;
            for (Map.Entry<?, ?> e : fields.entrySet()) {
                if (n++ == MAX_FIELDS) break;
                out.put(of(e.getKey()), e.getValue());
            }
        } catch (Throwable e) {
            // what was already copied stays
        }
        return out;
    }
}
