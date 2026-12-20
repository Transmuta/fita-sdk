package sh.fita;

import java.util.Map;

/**
 * The door of Fita's integration packages ({@code sh.fita:fita-logback}, {@code fita-log4j2},
 * {@code fita-spring-boot-starter}, {@code fita-ktor}) into the SDK. It is not part of the contract,
 * and the app does not need it: use {@link Fita}.
 *
 * <p>Like {@link Fita}, nothing here throws into the app.
 */
public final class FitaIntegration {
    private FitaIntegration() {}

    /**
     * Turns the SDK on, if nobody has yet (the app may have called {@code Fita.init} before the
     * framework). {@code true} if it turned on now.
     */
    public static boolean initIfNeeded(FitaOptions options) {
        Client c = Fita.client();
        synchronized (c) {
            if (c.initialized()) return false;
            c.init(options);
            return true;
        }
    }

    /** Is the SDK on and sending (it has a key, and was neither turned off nor closed)? */
    public static boolean active() {
        return Fita.client().isActive();
    }

    /**
     * A log that came from the app's logging, with Fita's level ({@code debug}, {@code info}, {@code warn},
     * {@code error}), the message already formatted, the fields, who wrote it, the time (in milliseconds) and
     * the error, if any. What is born on the SDK's threads, or in the {@code sh.fita} logger, is left out.
     */
    public static void log(String level, String message, Map<String, ?> fields, String logger, long timeMillis, Throwable error) {
        Fita.client().fromLogger(level, message, fields, logger, timeMillis, error);
    }

    /**
     * A library log ({@code true} when it turns on, {@code false} when it turns off): with it on and the
     * JUL to SLF4J bridge at the root, what the app writes through JUL arrives by it, and Fita's JUL bridge
     * stops sending, so nothing is sent twice.
     */
    public static void logLibrary(boolean on) {
        Fita.client().logLibrary(on);
    }

    /**
     * An error that escaped or that the framework turned into an error response, as unhandled. It is sent
     * only once: the same error (or one that has it as a cause) already sent, by {@code captureError} or by
     * another integration, is not sent again. Returns the event id, or {@code null}.
     */
    public static String captureUnhandled(Throwable error, String mechanism) {
        return Fita.client().captureUnhandled(error, mechanism, null);
    }

    /** Are request metrics on ({@code metrics} set to {@code all})? */
    public static boolean measuresRequests() {
        return Fita.client().measuresRequests();
    }

    /**
     * A request the app received, for {@code http.server.request.duration}: the method, the route template
     * ({@code /orders/{id}}, <b>never the URL</b>; {@code null} without one), the status ({@code null} if the
     * caller gave up before the response) and how many seconds it took.
     */
    public static void request(String method, String route, Integer status, double seconds) {
        Fita.client().request(method, route, status, seconds);
    }

    /** This thread's user (a copy, with the flags they saw), to carry to another one; or {@code null}. */
    public static Object person() {
        return Fita.client().people().copy();
    }

    /**
     * Puts the user from {@link #person()} on this thread (or nobody, with {@code null}) and returns the one
     * that was there, for {@link #leave(Object)}.
     */
    public static Object enter(Object person) {
        return Fita.client().people().enter(person instanceof Scope ? (Scope) person : null);
    }

    /** Puts back the user that was there before {@link #enter(Object)}. */
    public static void leave(Object previous) {
        try {
            Fita.client().people().leave(previous instanceof Scope ? (Scope) previous : null);
        } catch (Throwable e) {
            // never takes the app down
        }
    }

    /** A new user, with no flags seen, for {@link #enter(Object)}; {@code null} without an id. */
    public static Object personFor(String id) {
        return id == null || id.isEmpty() ? null : new Scope(id);
    }

    /**
     * A user that is only known later: {@code source} is asked whenever a log, an error or a flag needs the
     * user, until it answers an id (in Ktor, the login runs inside the route, after the call has started).
     * Until then, the user is nobody.
     */
    public static Object lazyPerson(java.util.function.Supplier<String> source) {
        return source == null ? null : new Scope(source);
    }

    /** The id of this thread's user, or {@code null}. */
    public static String userId() {
        Object p = person();
        return p instanceof Scope ? ((Scope) p).id() : null;
    }
}
