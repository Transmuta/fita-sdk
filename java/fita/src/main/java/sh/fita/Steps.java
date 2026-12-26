package sh.fita;

import java.util.function.Consumer;

/**
 * The outgoing calls as steps of the request that made them ({@link Trail}). Java has no place where every HTTP client
 * passes: whoever sees a call says it here (the span of a call, in the tracing package; the clients of Spring; the
 * {@code HttpClient} of {@link Fita#wrap(java.net.http.HttpClient)}).
 */
final class Steps {
    private Steps() {}

    // the call being made was already seen by someone: the span the javaagent opens inside it is not another step
    private static final ThreadLocal<Boolean> SEEN = new ThreadLocal<>();

    /**
     * A call that starts on this thread. Returns who to tell when it ends, on any thread, with the method, the address
     * and the status ({@code null} without a response); or {@code null} when it is no step of anyone.
     */
    static Consumer<Object[]> begin(Config config, People people) {
        RequestContext request = people.request();
        if (!config.breadcrumbs || request == null || SEEN.get() != null) return null;
        Trail trail = request.trail;
        return call -> {
            String url = Address.clean((String) call[1], config.fullPaths);
            // the SDK's own requests are not the app's steps
            if (url.isEmpty() || url.startsWith(config.host + "/")) return;
            trail.http(call[0] == null ? "GET" : (String) call[0], url, call[2] instanceof Number ? ((Number) call[2]).intValue() : null);
        };
    }

    /**
     * The call whoever asked for the step makes starts on this thread: nothing inside it is another step, until the
     * {@link AutoCloseable} is closed.
     */
    static Seen seen() {
        Boolean before = SEEN.get();
        SEEN.set(Boolean.TRUE);
        return () -> {
            if (before == null) SEEN.remove();
        };
    }

    /** What {@link #seen} gives. */
    interface Seen extends AutoCloseable {
        @Override
        void close();
    }
}
