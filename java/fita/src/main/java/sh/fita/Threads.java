package sh.fita;

import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.function.LongSupplier;

/**
 * The SDK's threads: daemon (they do not keep the process open), without inheriting the {@code
 * InheritableThreadLocal} of whoever creates them (the app's MDC, for example) and without the app's class
 * loader (in an application server, a thread that holds an app's class loader prevents it from being
 * unloaded).
 */
final class Threads {
    private Threads() {}

    // the SDK's threads carry this mark: what they write to the app's log (the JDK itself, the HttpClient) does
    // not go back to Fita, and never becomes another request
    private static final ThreadLocal<Boolean> MINE = new ThreadLocal<>();

    /** Is the current thread the SDK's? */
    static boolean mine() {
        return MINE.get() != null;
    }

    static Thread daemon(Runnable body, String name) {
        Thread t = new Thread(null, () -> {
            MINE.set(Boolean.TRUE);
            body.run();
        }, name, 0, false);
        t.setDaemon(true);
        try {
            t.setContextClassLoader(null);
        } catch (SecurityException e) {
            // carry on with the creator's
        }
        return t;
    }

    /** Creates and starts. Returns {@code null} if the JVM did not allow it (no memory for the thread). */
    static Thread start(Runnable body, String name) {
        try {
            Thread t = daemon(body, name);
            t.start();
            return t;
        } catch (Throwable e) {
            return null;
        }
    }

    /**
     * Repeats {@code step} on a separate thread until {@code stop} opens. {@code step} returns in how many
     * milliseconds to run again; the first one runs after {@code firstMs}.
     */
    static void repeat(String name, CountDownLatch stop, long firstMs, LongSupplier step) {
        start(() -> {
            long delay = firstMs;
            try {
                while (!stop.await(delay, TimeUnit.MILLISECONDS)) delay = step.getAsLong();
            } catch (InterruptedException e) {
                // the thread is ours, and someone told it to stop
            }
        }, name);
    }
}
