package sh.fita;

import java.util.concurrent.Callable;
import java.util.function.Supplier;

/**
 * Who the user of each thread is ({@code withUser}), and how they go to another one. It works with the SDK
 * off too: the app's body always runs.
 */
final class People {
    @SuppressWarnings("ThreadLocalUsage") // one per client, and the app has a single one; the tests have several
    private final ThreadLocal<Scope> scope = new ThreadLocal<>();

    /** This thread's user, if already known. */
    Scope current() {
        Scope s = scope.get();
        return s != null && s.id() != null ? s : null;
    }

    /** A copy of this thread's user (with the flags they have already seen), or {@code null}. */
    Scope copy() {
        try {
            Scope s = scope.get();
            return s == null ? null : s.copy();
        } catch (Throwable e) {
            return null;
        }
    }

    /** Puts the user (or nobody) on this thread and returns the one that was there, for {@link #leave}. */
    Scope enter(Scope person) {
        Scope previous = scope.get();
        try {
            set(person);
            String id = person == null ? null : person.knownId();
            if (id != null) Bridge.onUser(id);
        } catch (Throwable e) {
            // without the user, the body runs just the same
        }
        return previous;
    }

    /** Puts back the user that was there before {@link #enter}. */
    void leave(Scope previous) {
        set(previous);
    }

    private void set(Scope person) {
        if (person == null) scope.remove();
        else scope.set(person);
    }

    /** Runs {@code body} as the user {@code id}; without an id, as whoever was there. App errors pass through as is. */
    <T> T withUser(String id, Supplier<T> body) {
        if (id == null || id.isEmpty()) return body.get();
        Scope previous = enter(new Scope(id));
        try {
            return body.get();
        } finally {
            leave(previous);
        }
    }

    /**
     * What the task carries to the thread that runs it: the current user (a copy) and, with tracing, the
     * OpenTelemetry context. Captured when the task is created, like OpenTelemetry's {@code Context.wrap}.
     */
    final class Carried {
        private final Scope person = copy();
        private final Object context = Bridge.capture();

        <T> T call(Callable<T> body) throws Exception {
            return Bridge.within(context, () -> {
                // one copy each time: the same task may run on two threads
                Scope previous = enter(person == null ? null : person.copy());
                try {
                    return body.call();
                } finally {
                    leave(previous);
                }
            });
        }
    }

    Carried carry() {
        return new Carried();
    }
}
