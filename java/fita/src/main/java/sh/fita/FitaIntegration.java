package sh.fita;

import java.util.Map;
import java.util.function.Consumer;
import java.util.function.Supplier;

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

    /**
     * The same, with the request it broke: the method and the route's template ({@code /orders/{id}}), <b>never the
     * address</b>; {@code null} without one.
     */
    public static String captureUnhandled(Throwable error, String mechanism, String method, String route) {
        return Fita.client().captureUnhandled(error, mechanism, null, method, route);
    }

    /**
     * An error is coming out of what this integration ran: the user, the fields, the steps and the span of now go with
     * it, for whoever sends it from outside (the framework's error handler).
     */
    public static void remember(Throwable error) {
        Fita.client().people().remember(error);
    }

    /**
     * A request starts on this thread: from here on, the fields, the steps and the device are its own, and nobody is
     * signed in. Returns what was there, for {@link #leave(Object)}. {@code userAgent}: the header, for the flag rules
     * by device; {@code route}: gives the template once the framework knows it. Both can be {@code null}. The spans
     * born in a routine request ({@link #isRoutine}) do not go to Fita.
     */
    public static Object openRequest(String method, String path, String userAgent, Supplier<String> route) {
        return Fita.client().people().enter((People.State) newRequest(method, path, userAgent, route));
    }

    /** The same request, without putting it on this thread: for {@link #enter(Object)}, on those that work for it. */
    public static Object newRequest(String method, String path, String userAgent, Supplier<String> route) {
        return new People.State(null, RequestContext.open(userAgent, route, isRoutine(method, path)));
    }

    /**
     * The request of {@code carried} (from {@link #newRequest} or {@link #person()}; {@code null} for a new one) with this
     * user, from {@link #personFor(String)} or {@link #lazyPerson}, or with whoever was there, with {@code null}.
     */
    public static Object with(Object carried, Object person) {
        People.State around = carried instanceof People.State ? (People.State) carried : null;
        RequestContext request = around == null || around.request == null ? RequestContext.open(null, null, false) : around.request;
        return new People.State(person instanceof Scope ? (Scope) person : around == null ? null : around.person, request);
    }

    /** The request of {@code carried} with these fields too, as {@link Fita#withFields}. */
    public static Object withFields(Object carried, Map<String, ?> fields) {
        People.State around = (People.State) with(carried, null);
        return new People.State(around.person, around.request.with(fields));
    }

    /** Is the request routine (the health probe, the metrics scrape, a static file)? Then nobody measures it. */
    public static boolean isRoutine(String method, String path) {
        return Fita.client().isRoutine(method, path);
    }

    /** Does the {@code traceparent} go to this address ({@link FitaOptions#tracePropagationTargets})? */
    public static boolean isTarget(String url) {
        return Fita.client().isTarget(url);
    }

    /** A call the app makes through an HTTP client this integration sees: see {@link #outgoing}. */
    public static final class Outgoing {
        private final Consumer<Object[]> step;

        private Outgoing(Consumer<Object[]> step) {
            this.step = step;
        }

        /** The call ended, on any thread; {@code status}: {@code null} without a response. */
        public void ended(String method, String url, Integer status) {
            try {
                if (step != null && url != null) step.accept(new Object[] {method, url, status});
            } catch (Throwable e) {
                // never takes the app down
            }
        }

        /** What makes the call starts on this thread, and ends when this is closed: a span in it is no other step. */
        public Seen making() {
            Steps.Seen seen = step == null ? null : Steps.seen();
            return () -> {
                if (seen != null) seen.close();
            };
        }
    }

    /** What {@link Outgoing#making} gives. */
    @FunctionalInterface
    public interface Seen extends AutoCloseable {
        @Override
        void close();
    }

    /**
     * A call the app is about to make, as a step of the request on this thread. The address goes without the query and
     * without what can be a secret in it.
     */
    public static Outgoing outgoing() {
        return new Outgoing(Fita.client().step());
    }

    /** A span of the app, for what runs on more than one thread: see {@link #span}. */
    public static final class OpenSpan {
        private final Bridge.OpenSpan span;

        private OpenSpan(Bridge.OpenSpan span) {
            this.span = span;
        }

        /** Runs {@code body} inside the span, on this thread. What it throws passes through as it came. */
        public <T> T within(Supplier<T> body) {
            try {
                return Bridge.within(span.context, body::get);
            } catch (Exception e) {
                throw Client.<RuntimeException>same(e);
            }
        }

        /** Ends the span, with the error that came out of the work, or {@code null}. */
        public void end(Throwable error) {
            span.end(error);
        }
    }

    /** Opens a span as {@link Fita#span} does; {@code null} without tracing. Who opens it ends it. */
    public static OpenSpan span(String name, Map<String, ?> attributes) {
        Bridge.OpenSpan span = Client.openSpan(name, attributes);
        return span == null ? null : new OpenSpan(span);
    }

    /**
     * What this thread has (a copy of the user, with the flags they saw, and the request), to carry to another one; or
     * {@code null}.
     */
    public static Object person() {
        return Fita.client().people().copy();
    }

    /**
     * Puts what came from {@link #person()} on this thread, or a new user ({@link #personFor}) in the request already
     * here; with {@code null}, nobody and no request. Returns what was there, for {@link #leave(Object)}.
     */
    public static Object enter(Object person) {
        People people = Fita.client().people();
        if (person instanceof Scope) return people.enter((Scope) person);
        return people.enter(person instanceof People.State ? (People.State) person : null);
    }

    /** Puts back what was there before {@link #enter(Object)}. */
    public static void leave(Object previous) {
        try {
            Fita.client().people().leave(previous instanceof People.State ? (People.State) previous : null);
        } catch (Throwable e) {
            // never takes the app down
        }
    }

    /** A new user, with no flags seen, for {@link #enter(Object)}; {@code null} without an id. */
    public static Object personFor(String id) {
        return personFor(id, null);
    }

    /** The same, with the traits of {@link Fita#withUser(String, Map, Runnable)}. */
    public static Object personFor(String id, Map<String, ?> traits) {
        String known = Person.id(id);
        return known == null ? null : new Scope(known, traits == null ? Map.of() : Person.traits(traits));
    }

    /**
     * A user that is only known later: {@code source} is asked whenever a log, an error or a flag needs the
     * user, until it answers an id (in Ktor, the login runs inside the route, after the call has started).
     * Until then, the user is nobody.
     */
    public static Object lazyPerson(Supplier<String> source) {
        return source == null ? null : new Scope(source);
    }

    /** The id of this thread's user, or {@code null}. */
    public static String userId() {
        Scope person = Fita.client().people().current();
        return person == null ? null : person.id();
    }
}
