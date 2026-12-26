package sh.fita.android;

import java.util.Arrays;
import java.util.Collection;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Set;

/**
 * Who the user is, as the app says it in {@code identify}, and the two things made of it ({@code contract/person.json}):
 * what decides a flag ({@link #context}) and what goes to Fita to be kept ({@link #kept}).
 */
final class Person {
    // what an app nobody signed in to writes by accident (String.valueOf(null))
    private static final Set<String> NOBODY = new HashSet<>(Arrays.asList("", "undefined", "null", "NaN"));

    final String id;
    private final String email;
    private final String company;
    private final Map<String, Object> properties;

    private Person(String id, String email, String company, Map<String, Object> properties) {
        this.id = Text.cut(id, 128);
        this.email = email;
        this.company = company;
        this.properties = properties;
    }

    /** The user, or {@code null} for nobody: the visitors must not all become one user called "null". */
    static Person of(String id, Map<String, ?> traits) {
        if (id == null || NOBODY.contains(id.trim())) return null;
        return new Person(id, text(get(traits, "email")), text(get(traits, "company")), properties(get(traits, "properties")));
    }

    // the map belongs to the app, and may break: the user still counts, without what cannot be read
    private static Object get(Map<String, ?> traits, String name) {
        try {
            return traits != null ? traits.get(name) : null;
        } catch (Throwable e) {
            return null;
        }
    }

    private static String text(Object v) {
        String s = v instanceof CharSequence ? Text.of(v) : "";
        return s.isEmpty() ? null : s;
    }

    /** The properties that are a text, a number or a boolean: only those decide a flag. */
    private static Map<String, Object> properties(Object given) {
        Map<String, Object> out = new LinkedHashMap<>();
        if (!(given instanceof Map)) return out;
        for (Map.Entry<String, Object> e : Text.fields((Map<?, ?>) given).entrySet()) {
            Object v = e.getValue();
            if (v instanceof CharSequence || v instanceof Enum) out.put(e.getKey(), Text.of(v));
            else if (v instanceof Boolean || (v instanceof Number && Json.finite(((Number) v).doubleValue()))) out.put(e.getKey(), v);
        }
        return out;
    }

    /** What a flag is decided with. {@code user}: null for nobody, and then the device is the one that has the flag. */
    static Map<String, Object> context(Person user, String visitorId) {
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("id", user != null ? user.id : visitorId);
        if (user != null) {
            if (user.email != null) out.put("email", user.email);
            if (user.company != null) out.put("company", user.company);
            if (!user.properties.isEmpty()) out.put("properties", user.properties);
        }
        out.put("device", "app");
        return out;
    }

    /** Would Fita decide the same flags for both? The same user with another plan may get other flags. */
    static boolean sameFlags(Person a, Person b) {
        return a != null && b != null && context(a, "").equals(context(b, ""));
    }

    /**
     * The traits of the {@code identify} event. Of the properties, only those the app chose to keep: a free field can
     * hold what nobody meant to store.
     */
    Map<String, Object> kept(Collection<String> keep) {
        Map<String, Object> out = new LinkedHashMap<>();
        if (email != null) out.put("email", email);
        if (company != null) out.put("company", company);
        Map<String, Object> some = new LinkedHashMap<>(properties);
        some.keySet().retainAll(keep);
        if (!some.isEmpty()) out.put("properties", some);
        return out;
    }
}
