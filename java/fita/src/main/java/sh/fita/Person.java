package sh.fita;

import java.util.Collection;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Set;

/**
 * Who the user is, as the app says it ({@code withUser}, {@code identify}), and the two things made of it
 * ({@code contract/person.json}): what decides a flag and what {@code identify} sends to be kept in Analytics.
 */
final class Person {
    private Person() {}

    // what an app that is not signed in writes by accident (String.valueOf(null))
    private static final Set<String> NOBODY = Set.of("", "undefined", "null", "NaN");
    private static final String[] TEXTS = {"email", "name", "company", "device"};

    /** The user's id, or {@code null} for nobody: the visitors must not all become one user called "null". */
    static String id(String id) {
        return id == null || NOBODY.contains(id.trim()) ? null : id;
    }

    /**
     * The traits the app gave: the texts that are not empty, and the properties that are a text, a number or a boolean.
     */
    static Map<String, Object> traits(Map<?, ?> given) {
        Map<String, Object> all = Fields.copy(given);
        Map<String, Object> out = new LinkedHashMap<>();
        for (String name : TEXTS) {
            Object v = all.get(name);
            if (v instanceof CharSequence && ((CharSequence) v).length() > 0) out.put(name, Text.of(v));
        }
        if (all.get("properties") instanceof Map) {
            Map<String, Object> properties = new LinkedHashMap<>();
            for (Map.Entry<String, Object> e : Fields.copy((Map<?, ?>) all.get("properties")).entrySet()) {
                Object v = e.getValue();
                if (v instanceof CharSequence || v instanceof Enum) properties.put(e.getKey(), Text.of(v));
                else if (v instanceof Boolean || (v instanceof Number && Double.isFinite(((Number) v).doubleValue()))) {
                    properties.put(e.getKey(), v);
                }
            }
            out.put("properties", properties);
        }
        return out;
    }

    /** Adds what {@code identify} said to who the user already was: the properties add up, and the last one wins. */
    @SuppressWarnings("unchecked")
    static void merge(Map<String, Object> user, Map<String, Object> known) {
        Map<String, Object> properties = new LinkedHashMap<>();
        for (Object p : new Object[] {user.get("properties"), known.get("properties")}) {
            if (p instanceof Map) properties.putAll((Map<String, Object>) p);
        }
        user.putAll(known);
        if (!properties.isEmpty()) user.put("properties", properties);
    }

    /** What a flag is decided with. {@code user}: null for nobody; {@code device}: the request's, for whom the app did not say one. */
    static Map<String, Object> context(Map<String, Object> user, String device) {
        Map<String, Object> out = new LinkedHashMap<>();
        Object on = device;
        if (user != null) {
            for (String name : new String[] {"id", "email", "company"}) if (user.get(name) != null) out.put(name, user.get(name));
            Object properties = user.get("properties");
            if (properties instanceof Map && !((Map<?, ?>) properties).isEmpty()) out.put("properties", properties);
            if (user.get("device") != null) on = user.get("device");
        }
        if (on != null) out.put("device", on);
        return out;
    }

    /**
     * The traits of the {@code identify} event. Of the properties, only those the app chose to keep: a free field can
     * hold what nobody meant to store. The name is never sent.
     */
    static Map<String, Object> kept(Map<String, Object> traits, Collection<String> keep) {
        Map<String, Object> out = new LinkedHashMap<>();
        for (String name : new String[] {"email", "company"}) if (traits.get(name) != null) out.put(name, traits.get(name));
        if (traits.get("properties") instanceof Map) {
            Map<Object, Object> properties = new LinkedHashMap<>((Map<?, ?>) traits.get("properties"));
            properties.keySet().retainAll(keep);
            if (!properties.isEmpty()) out.put("properties", properties);
        }
        return out;
    }
}
