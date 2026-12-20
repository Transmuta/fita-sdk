package sh.fita;

import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.function.Supplier;

/** The user and the flags they saw, for whoever is inside {@code withUser} (kept by {@link People}). */
final class Scope {
    // touched by several threads at once only in the child coroutines of a Ktor call, which share the
    // user: the maps are synchronized, and whoever iterates uses flags()
    final Map<String, String> user = Collections.synchronizedMap(new LinkedHashMap<>());
    final Map<String, String> flags = Collections.synchronizedMap(new LinkedHashMap<>());
    // the user that is only known later (in Ktor, the login runs inside the route): the id comes from source the
    // first time someone asks and it answers; until then, the user is nobody
    private final Supplier<String> source;
    private volatile boolean resolved;

    Scope(String id) {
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
                v = source.get();
            } catch (Throwable e) {
                // without the user
            }
            if (v == null || v.isEmpty()) return null;
            synchronized (user) {
                if (!resolved) {
                    user.put("id", v);
                    resolved = true;
                    Bridge.onUser(v);
                }
            }
        }
        return user.get("id");
    }

    /** The id, without asking source. */
    String knownId() {
        return resolved ? user.get("id") : null;
    }

    /** A copy for another thread: each one only touches its own. */
    Scope copy() {
        String id = id();
        Scope c = id != null ? new Scope(id) : new Scope(source);
        synchronized (user) {
            c.user.putAll(user);
        }
        c.flags.putAll(flags());
        return c;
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
