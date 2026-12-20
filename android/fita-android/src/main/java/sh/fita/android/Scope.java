package sh.fita.android;

import java.util.LinkedHashMap;
import java.util.Map;

/**
 * Who is in the app, on which screen, and the variants the user saw: what every log, error and crash carries.
 *
 * <p>A native code crash cannot ask anything at the moment it happens. So whoever records it
 * ({@code fita-android-ndk}) receives from here, on each change, what it needs to carry.
 */
final class Scope {
    /** The user from {@code identify}. The email and the company are only for the flags. */
    static final class Person {
        final String id;
        final String email;
        final String company;

        Person(String id, String email, String company) {
            this.id = Text.cut(id, 128);
            this.email = email;
            this.company = company;
        }
    }

    private final Config config;
    private final Device device;
    private final Guard guard;
    private volatile Person person;
    private volatile String screen;
    private final Map<String, String> seen = new LinkedHashMap<>(); // the lock is the map itself

    private final Object listening = new Object();
    private FitaBridge.ScopeListener listener;
    private Map<String, Object> contexts; // the device does not change: read once, when someone starts listening

    Scope(Config config, Device device, Guard guard) {
        this.config = config;
        this.device = device;
        this.guard = guard;
    }

    /**
     * The screen's path, the same in every mobile SDK: with the leading slash, like those on the web
     * ({@code checkout} is {@code /checkout}), and the name as the app wrote it.
     */
    static String path(String name) {
        String cut = Text.cut(name, 1000);
        return cut.startsWith("/") ? cut : "/" + cut;
    }

    /** The user, or {@code null} before {@code identify}. */
    Person person() {
        return person;
    }

    /** The current screen's path, or {@code null}. */
    String screen() {
        return screen;
    }

    /** Says who the user is. {@code true} if it was another one (or nobody). */
    boolean identify(Person now) {
        Person before = person;
        boolean changed = before == null || !before.id.equals(now.id);
        person = now;
        if (changed) changed();
        return changed;
    }

    /** The current screen, already as a path. */
    void show(String path) {
        boolean moved = !path.equals(screen);
        screen = path;
        if (moved) changed();
    }

    /** The user saw this variant. */
    void see(String flag, String variant) {
        String before;
        synchronized (seen) {
            before = seen.put(flag, variant);
        }
        if (!variant.equals(before)) changed();
    }

    /** Replaces everything at once: the outer SDK is the one that knows ({@link FitaBridge#scope}). */
    void replace(String userId, Map<String, String> flags, String screenName) {
        person = userId == null || userId.isEmpty() ? null : new Person(userId, null, null);
        synchronized (seen) {
            seen.clear();
            if (flags != null) {
                for (Map.Entry<String, String> e : flags.entrySet()) {
                    if (e.getKey() != null && e.getValue() != null) seen.put(e.getKey(), e.getValue());
                }
            }
        }
        screen = screenName == null || screenName.isEmpty() ? null : path(screenName);
        changed();
    }

    /** Puts the variant of each flag seen into {@code out}, as {@code flag.<name>}. */
    void putFlags(Map<String, Object> out) {
        synchronized (seen) {
            for (Map.Entry<String, String> f : seen.entrySet()) out.put("flag." + f.getKey(), f.getValue());
        }
    }

    /** The error's {@code tags}: the service, the variants and the screen. */
    Map<String, Object> tags() {
        Map<String, Object> tags = new LinkedHashMap<>();
        tags.put("service", config.service);
        putFlags(tags);
        String s = screen;
        if (s != null) tags.put("screen", s);
        return tags;
    }

    /** Puts the error's {@code user} into {@code out}, if there is a user. Only the id: Fita already knows the rest. */
    void putUser(Map<String, Object> out) {
        Person p = person;
        if (p == null) return;
        Map<String, Object> user = new LinkedHashMap<>();
        user.put("id", p.id);
        out.put("user", user);
    }

    // ----- for the native crash -----

    /** Calls {@code next} now, and on each change. */
    void listen(FitaBridge.ScopeListener next) {
        synchronized (listening) {
            contexts = device.contexts();
            listener = next;
        }
        changed();
    }

    /** Nobody listens anymore. */
    void unlisten() {
        synchronized (listening) {
            listener = null;
        }
    }

    private void changed() {
        synchronized (listening) {
            if (listener == null) return;
            try {
                Map<String, Object> scope = new LinkedHashMap<>();
                scope.put("env", config.env);
                if (config.release != null) scope.put("release", config.release);
                putUser(scope);
                scope.put("tags", tags());
                scope.put("contexts", contexts);
                listener.changed(Json.writeBytes(scope));
            } catch (Throwable e) {
                guard.warn("scope", "the native crash kept the previous user and screen: " + Text.of(e));
            }
        }
    }
}
