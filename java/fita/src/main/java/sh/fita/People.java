package sh.fita;

import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Objects;
import java.util.concurrent.Callable;
import java.util.concurrent.CompletionException;
import java.util.concurrent.CompletionStage;
import java.util.function.Supplier;

/**
 * Who the user of each thread is ({@code withUser}), what goes with everything inside it ({@code withFields}), and how
 * they go to another thread. It works with the SDK off too: the app's body always runs.
 */
final class People {
    /** What a thread has at a moment: the user, or null for nobody, and the request, or null outside one. */
    static final class State {
        final Scope person;
        final RequestContext request;

        State(Scope person, RequestContext request) {
            this.person = person;
            this.request = request;
        }
    }

    /** What an error leaves behind when it comes out of a block: whose it was, and the span it came from. */
    static final class Origin {
        final State state;
        final Map<String, Object> span;

        Origin(State state, Map<String, Object> span) {
            this.state = state;
            this.span = span;
        }
    }

    @SuppressWarnings("ThreadLocalUsage") // one per client, and the app has a single one; the tests have several
    private final ThreadLocal<State> state = new ThreadLocal<>();
    private final IdentityMemory<Origin> origins = new IdentityMemory<>();

    /** This thread's user, if already known. */
    Scope current() {
        State s = state.get();
        return s != null && s.person != null && s.person.id() != null ? s.person : null;
    }

    /** This thread's request, or {@code null} outside one. */
    RequestContext request() {
        State s = state.get();
        return s == null ? null : s.request;
    }

    /** A copy of what this thread has (the user with the flags they have already seen), or {@code null}. */
    State copy() {
        try {
            State s = state.get();
            return s == null || s.person == null ? s : new State(s.person.copy(), s.request);
        } catch (Throwable e) {
            return null;
        }
    }

    /** Puts {@code next} on this thread and returns what was there, for {@link #leave}. */
    State enter(State next) {
        State previous = state.get();
        try {
            set(next);
            String id = next == null || next.person == null ? null : next.person.knownId();
            if (id != null) Bridge.onUser(id);
        } catch (Throwable e) {
            // without the user, the body runs just the same
        }
        return previous;
    }

    /** Puts the user on this thread, in the request around it or, without one, in a new one. */
    State enter(Scope person) {
        RequestContext around = request();
        return enter(new State(person, around != null ? around : RequestContext.open(null, null, false)));
    }

    /** Opens a request of its own, with nobody in it. */
    State open(String userAgent, Supplier<String> route) {
        return enter(new State(null, RequestContext.open(userAgent, route, false)));
    }

    /** Puts back what was there before {@link #enter}. */
    void leave(State previous) {
        set(previous);
    }

    private void set(State next) {
        if (next == null) state.remove();
        else state.set(next);
    }

    /**
     * Keeps whose an error was when it comes out of a block, for whoever catches it outside: the framework's error
     * handler runs there, and it is the one that sends the 500.
     */
    void remember(Throwable error) {
        remember(error, state.get(), span());
    }

    private static Map<String, Object> span() {
        Map<String, Object> out = new LinkedHashMap<>();
        Bridge.putSpan(out);
        return out;
    }

    private void remember(Throwable error, State from, Map<String, Object> span) {
        try {
            if (error == null || from == null) return;
            Origin first = copied(error);
            origins.put(error, first != null ? first : new Origin(from, span));
            // what a future gives comes wrapped, and the app may look at what is inside
            if (error instanceof CompletionException && error.getCause() != null) origins.put(error.getCause(), new Origin(from, span));
        } catch (Throwable e) {
            // without it, the error goes with what is around whoever sends it
        }
    }

    /**
     * With assertions on, a coroutine throws a copy of the error at each {@code withContext}, with the first one as its
     * cause: whose it was is what the first one says, and not the block outside.
     */
    private Origin copied(Throwable error) {
        Throwable cause = error.getCause();
        boolean copy = cause != null && cause.getClass() == error.getClass() && Objects.equals(cause.getMessage(), error.getMessage());
        return copy ? origins.get(cause) : null;
    }

    /** Whose the error was, or {@code null}. */
    Origin originOf(Throwable error) {
        return error == null ? null : origins.ofChain(error);
    }

    /** Runs {@code body} as the user {@code id}; for nobody, as whoever was there. App errors pass through as is. */
    <T> T withUser(String id, Map<String, ?> traits, Supplier<T> body) {
        String known = Person.id(id);
        if (known == null) return body.get();
        Scope person = new Scope(known, traits == null ? Map.of() : Person.traits(traits));
        return within(enter(person), body);
    }

    /** Runs {@code body} with the fields added to those around. */
    <T> T withFields(Map<String, ?> fields, Supplier<T> body) {
        State around = state.get();
        RequestContext request = around == null || around.request == null ? RequestContext.open(null, null, false) : around.request;
        return within(enter(new State(around == null ? null : around.person, request.with(fields))), body);
    }

    private <T> T within(State previous, Supplier<T> body) {
        State mine = state.get();
        try {
            T result = body.get();
            if (!(result instanceof CompletionStage)) return result;
            // one that fails later, on another thread, is remembered as one thrown here
            Map<String, Object> span = span();
            return Following.follow(result, error -> remember(error, mine, span));
        } catch (Throwable e) {
            remember(e, mine, span());
            throw e;
        } finally {
            leave(previous);
        }
    }

    /**
     * What the task carries to the thread that runs it: the current user (a copy), the request and, with tracing, the
     * OpenTelemetry context. Captured when the task is created, like OpenTelemetry's {@code Context.wrap}.
     */
    final class Carried {
        private final State carried = copy();
        private final Object context = Bridge.capture();

        <T> T call(Callable<T> body) throws Exception {
            return Bridge.within(context, () -> {
                // one copy each time: the same task may run on two threads
                State mine = carried == null || carried.person == null ? carried : new State(carried.person.copy(), carried.request);
                State previous = enter(mine);
                try {
                    return body.call();
                } catch (Throwable e) {
                    remember(e, mine, span());
                    throw e;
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
