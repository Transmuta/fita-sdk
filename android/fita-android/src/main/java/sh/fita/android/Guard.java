package sh.fita.android;

import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;

/**
 * What keeps an SDK error from reaching the app: every public call runs through here, and an internal error
 * becomes a warning in Logcat, at most once a minute for each topic.
 */
final class Guard {
    /** Java's {@code Supplier}, which on Android only exists from API 24 on. */
    interface Body<T> {
        T run();
    }

    // the android.util.Log levels, which the JVM tests do not have
    static final int DEBUG = 3;
    static final int WARN = 5;
    static final int ERROR = 6;

    private static final long SAME_TOPIC_NANOS = 60_000_000_000L;

    private final Device device;
    // is the thread already inside the SDK? A call that the toString of an app object makes, while the SDK
    // reads it, does not come back here
    @SuppressWarnings("ThreadLocalUsage") // one per client, and the app has only one; the tests have several
    private final ThreadLocal<boolean[]> inside = new ThreadLocal<boolean[]>() {
        @Override
        protected boolean[] initialValue() {
            return new boolean[1];
        }
    };
    private final Map<String, Long> warned = new ConcurrentHashMap<>();

    Guard(Device device) {
        this.device = device;
    }

    /** Runs {@code body}; if it throws, or if the thread is already inside the SDK, it is the {@code fallback}. */
    <T> T call(String name, T fallback, Body<T> body) {
        boolean[] in = inside.get();
        if (in[0]) return fallback;
        in[0] = true;
        try {
            return body.run();
        } catch (Throwable e) {
            // Text.of: the error may be one of the app's, which also breaks when turned into text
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

    /** A warning in Logcat, at most one a minute for each topic. */
    void warn(String topic, String message) {
        long now = System.nanoTime();
        Long last = warned.get(topic);
        if (last != null && now - last < SAME_TOPIC_NANOS) return;
        warned.put(topic, now);
        print(WARN, message);
    }

    void print(int priority, String message) {
        device.print(priority, message);
    }
}
