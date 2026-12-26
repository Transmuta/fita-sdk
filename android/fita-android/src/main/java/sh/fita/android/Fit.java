package sh.fita.android;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * Makes a log or an event fit in what Fita takes with the public key: a larger one is dropped there, and the app would
 * never know. An error with its causes easily passes it. The longest texts lose their end (the start of a stack is where
 * it broke) and, if that is not enough, the largest fields go. It runs after the redaction: a cut never uncovers a secret.
 */
final class Fit {
    private Fit() {}

    static final int MAX_BYTES = 8 * 1024;
    private static final int[] TEXTS = {2000, 1000, 500, 200};
    // what Fita needs to know whose it is and what it is about
    private static final Set<String> KEPT = new HashSet<>(Arrays.asList("type", "name", "flag", "variant", "person_id", "visitor_id",
            "session_id", "user_id", "service", "env", "release", "dt", "device", "level", "message"));

    static byte[] encode(Map<String, Object> item, Guard guard) {
        byte[] whole = Json.writeBytes(item);
        if (whole.length <= MAX_BYTES) return whole;
        guard.warn("fit", "a log or an event passed the 8 KB Fita takes from an app: its longest texts were cut.");
        Map<String, Object> out = item;
        for (int max : TEXTS) {
            out = new LinkedHashMap<>();
            for (Map.Entry<String, Object> e : item.entrySet()) {
                boolean whose = KEPT.contains(e.getKey()) && !e.getKey().equals("message");
                out.put(e.getKey(), whose ? e.getValue() : cut(e.getValue(), max));
            }
            byte[] shorter = Json.writeBytes(out);
            if (shorter.length <= MAX_BYTES) return shorter;
        }
        return withoutTheLargest(out);
    }

    private static Object cut(Object v, int max) {
        if (v instanceof String) return ((String) v).length() > max ? Text.cut((String) v, max) + "…" : v;
        if (v instanceof Map) {
            Map<Object, Object> out = new LinkedHashMap<>();
            for (Map.Entry<?, ?> e : ((Map<?, ?>) v).entrySet()) out.put(e.getKey(), cut(e.getValue(), max));
            return out;
        }
        if (v instanceof List) {
            List<Object> out = new ArrayList<>();
            for (Object one : (List<?>) v) out.add(cut(one, max));
            return out;
        }
        return v;
    }

    private static byte[] withoutTheLargest(Map<String, Object> item) {
        Map<String, Integer> sizes = new LinkedHashMap<>();
        for (Map.Entry<String, Object> e : item.entrySet()) {
            if (!KEPT.contains(e.getKey())) sizes.put(e.getKey(), Json.write(e.getValue()).length());
        }
        byte[] out = Json.writeBytes(item);
        while (out.length > MAX_BYTES && !sizes.isEmpty()) {
            String largest = null;
            for (Map.Entry<String, Integer> e : sizes.entrySet()) if (largest == null || e.getValue() > sizes.get(largest)) largest = e.getKey();
            sizes.remove(largest);
            item.remove(largest);
            out = Json.writeBytes(item);
        }
        return out;
    }
}
