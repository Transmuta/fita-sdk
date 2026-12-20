package sh.fita;

import java.util.LinkedHashMap;
import java.util.Map;

/** The fields the app passed in a call, copied before the SDK touches them. */
final class Fields {
    private Fields() {}

    /**
     * A copy of the fields, never null. The map belongs to the app, and may break while being read (another
     * thread changed it, for example): whatever could be read is sent, and the call is not lost.
     */
    static Map<String, Object> copy(Map<?, ?> fields) {
        Map<String, Object> out = new LinkedHashMap<>();
        if (fields == null) return out;
        try {
            for (Map.Entry<?, ?> e : fields.entrySet()) out.put(Text.of(e.getKey()), e.getValue());
        } catch (Throwable e) {
            // keep what was already copied
        }
        return out;
    }
}
