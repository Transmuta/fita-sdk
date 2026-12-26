package sh.fita;

import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.function.Supplier;

/** The user and the flags they saw, for whoever is inside {@code withUser} (kept by {@link People}). */
final class Scope {
    // touched by several threads at once only in the child coroutines of a Ktor call, which share the
    // user: the maps are synchronized, and whoever iterates uses user() and flags()
    private final Map<String, Object> user = Collections.synchronizedMap(new LinkedHashMap<>());
    private final Map<String, String> flags = Collections.synchronizedMap(new LinkedHashMap<>());
    // the user that is only known later (in Ktor, the login runs inside the route): the id comes from source the
    // first time someone asks and it answers; until then, the user is nobody
    private final Supplier<String> source;
    private volatile boolean resolved;

    /** {@code traits}: from {@link Person#traits}. */
    Scope(String id, Map<String, Object> traits) {
        user.putAll(traits);
        user.put("id", id);
        source = null;
        resolved = true;
    }

    Scope(Supplier<String> source) {
        this.source = source;
    }

    /** The user's id, or {@code null} while they are not known. */
    String id() {
        if (!resolved) {
            String v = null;
            try {
                v = Person.id(source.get());
            } catch (Throwable e) {
                // without the user
            }
            if (v == null) return null;
            synchronized (user) {
                if (!resolved) {
                    user.put("id", v);
                    resolved = true;
                    Bridge.onUser(v);
                }
            }
        }
        return (String) user.get("id");
    }

    /** The id, without asking source. */
    String knownId() {
        return resolved ? (String) user.get("id") : null;
    }

    /** A copy for another thread: each one only touches its own. */
    Scope copy() {
        String id = id();
        Scope c = id != null ? new Scope(id, user()) : new Scope(source);
        c.flags.putAll(flags());
        return c;
    }

    /** The id and the traits, in a copy. */
    Map<String, Object> user() {
        synchronized (user) {
            return new LinkedHashMap<>(user);
        }
    }

    /** Adds what {@code identify} said of this same user. */
    void know(Map<String, Object> traits) {
        synchronized (user) {
            Person.merge(user, traits);
        }
    }

    /** The user saw this variant. */
    void saw(String flag, String variant) {
        flags.put(flag, variant);
    }

    /** The flags the user saw, in a copy to iterate over. */
    Map<String, String> flags() {
        synchronized (flags) {
            return new LinkedHashMap<>(flags);
        }
    }

    /** Puts the variant of each flag seen in {@code out}, as {@code flag.<name>}. */
    void putFlags(Map<String, Object> out) {
        for (Map.Entry<String, String> f : flags().entrySet()) out.put("flag." + f.getKey(), f.getValue());
    }
}
