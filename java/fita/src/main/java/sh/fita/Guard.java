package sh.fita;

import java.io.PrintStream;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.function.Supplier;

/**
 * What keeps an SDK error from reaching the app: every public call runs through here, and an internal error
 * becomes a warning on stderr, at most once a minute for each topic.
 */
final class Guard {
    private static final String PREFIX = "[fita]";
    private static final long SAME_TOPIC_NANOS = 60_000_000_000L;

    private final PrintStream stderr;
    // is the thread already inside the SDK? A log that the toString of an app object writes, while the SDK reads
    // it, does not come back here
    private final ThreadLocal<boolean[]> inside = ThreadLocal.withInitial(() -> new boolean[1]);
    private final Map<String, Long> warned = new ConcurrentHashMap<>();

    /** {@code stderr}: where warnings go; {@code null} is the {@code System.err} at the time of the warning. */
    Guard(PrintStream stderr) {
        this.stderr = stderr;
    }

    /** Runs {@code body}; if it throws, or if the thread is already inside the SDK, it is the {@code fallback}. */
    <T> T call(String name, T fallback, Supplier<T> body) {
        boolean[] in = inside.get();
        if (in[0]) return fallback;
        in[0] = true;
        try {
            return body.get();
        } catch (Throwable e) {
            warn("internal:" + name, "internal error in " + name + ", the app carries on: " + Text.of(e));
            return fallback;
        } finally {
            in[0] = false;
        }
    }

    void run(String name, Runnable body) {
        call(name, null, () -> {
            body.run();
            return null;
        });
    }

    /**
     * A warning on stderr, at most one a minute for each topic. It does not go through {@code
     * java.util.logging}, so it does not come back to Fita as a log.
     */
    void warn(String topic, String message) {
        long now = System.nanoTime();
        Long last = warned.get(topic);
        if (last != null && now - last < SAME_TOPIC_NANOS) return;
        warned.put(topic, now);
        print(message);
    }

    void print(String message) {
        try {
            (stderr != null ? stderr : System.err).println(PREFIX + " " + message);
        } catch (Throwable e) {
            // not even the warning takes the app down
        }
    }
}
