package sh.fita;

import java.time.Duration;
import java.util.Map;
import java.util.concurrent.Callable;
import java.util.concurrent.Executor;
import java.util.concurrent.ExecutorService;
import java.util.function.Supplier;

/**
 * The Fita SDK for the JVM (https://fita.sh/docs/sdk): logs, errors, metrics, Analytics and Flags, in
 * Java and in Kotlin.
 *
 * <pre>{@code
 * Fita.init(new FitaOptions().service("checkout")); // the secret key comes from FITA_KEY
 *
 * Fita.withUser(order.customerId(), () -> {
 *     if (Fita.flag("free-shipping", false)) applyFreeShipping(order);
 *     Fita.info("charged", Map.of("order", order.id()));
 * });
 * }</pre>
 *
 * <p>No call here throws into the app: an internal error becomes a warning on stderr, once a minute
 * per topic. Standard library only: whoever installs it gets no third-party code. Traces are in
 * {@code sh.fita:fita-tracing}.
 */
public final class Fita {
    private Fita() {}

    private static final Client CLIENT = new Client(null, null);

    static Client client() {
        return CLIENT;
    }

    /** The SDK version. */
    public static final String VERSION = Version.VALUE;

    /** Turns the SDK on with what comes from the environment ({@code FITA_KEY}, {@code FITA_SERVICE}…). */
    public static void init() {
        CLIENT.init(null);
    }

    /** Turns the SDK on. Environment variables win over what is passed here. */
    public static void init(FitaOptions options) {
        CLIENT.init(options);
    }

    /** A {@code debug} log. */
    public static void debug(String message) {
        CLIENT.log("debug", message, null);
    }

    /** A {@code debug} log, with fields. */
    public static void debug(String message, Map<String, ?> fields) {
        CLIENT.log("debug", message, fields);
    }

    /** An {@code info} log. */
    public static void info(String message) {
        CLIENT.log("info", message, null);
    }

    /** An {@code info} log, with fields. */
    public static void info(String message, Map<String, ?> fields) {
        CLIENT.log("info", message, fields);
    }

    /** A {@code warn} log. */
    public static void warn(String message) {
        CLIENT.log("warn", message, null);
    }

    /** A {@code warn} log, with fields. */
    public static void warn(String message, Map<String, ?> fields) {
        CLIENT.log("warn", message, fields);
    }

    /** An {@code error} log. */
    public static void error(String message) {
        CLIENT.log("error", message, null);
    }

    /** An {@code error} log, with fields. */
    public static void error(String message, Map<String, ?> fields) {
        CLIENT.log("error", message, fields);
    }

    /**
     * Sends an error, with the chain of causes and the stack. Returns the event id (the same one Fita
     * shows), or {@code null}.
     */
    public static String captureError(Throwable error) {
        return CLIENT.captureError(error, null);
    }

    /** Sends an error with fields. */
    public static String captureError(Throwable error, Map<String, ?> fields) {
        return CLIENT.captureError(error, fields);
    }

    /** Says who the user is. */
    public static void identify(String id) {
        CLIENT.identify(id, null);
    }

    /**
     * Says who the user is, with {@code email}, {@code name} and {@code company}. Inside the same user's
     * {@code withUser}, the e-mail and the company also count for the flags.
     */
    public static void identify(String id, Map<String, ?> traits) {
        CLIENT.identify(id, traits);
    }

    /** A custom event. */
    public static void track(String event) {
        CLIENT.track(event, null);
    }

    /** A custom event, with properties. The {@code revenue} property, in Brazilian reais, becomes revenue. */
    public static void track(String event, Map<String, ?> properties) {
        CLIENT.track(event, properties);
    }

    /** A number from the app where the last one of the minute counts, like the size of a queue. */
    public static void metric(String name, Number value) {
        CLIENT.metric(name, value, null, null, null);
    }

    /** A number from the app, with labels (text, a number, a boolean or an enum). */
    public static void metric(String name, Number value, Map<String, ?> labels) {
        CLIENT.metric(name, value, labels, null, null);
    }

    /**
     * A number from the app, with its type: {@code COUNTER} adds up the calls (the orders placed),
     * {@code HISTOGRAM} keeps how they are spread (for the p95) and {@code GAUGE}, the default, keeps the
     * last one. It adds up in the process and is sent once a minute, one point per combination of
     * {@code labels}: calling it on every request is cheap, but what changes on each one (the order id)
     * cannot be a label.
     *
     * <pre>{@code
     * Fita.metric("orders", 1, Map.of("gateway", "pix"), MetricType.COUNTER);
     * }</pre>
     */
    public static void metric(String name, Number value, Map<String, ?> labels, MetricType type) {
        CLIENT.metric(name, value, labels, type, null);
    }

    /**
     * Like {@link #metric(String, Number, Map, MetricType)}, with the unit, as in OpenTelemetry:
     * {@code s}, {@code ms}, {@code By} (bytes), {@code 1} (from 0 to 1).
     */
    public static void metric(String name, Number value, Map<String, ?> labels, MetricType type, String unit) {
        CLIENT.metric(name, value, labels, type, unit);
    }

    /** On or off. Answers right away, with the rules in memory; without them, the {@code fallback}. */
    public static boolean flag(String name, boolean fallback) {
        return CLIENT.flag(name, fallback);
    }

    /**
     * The variant (variant flag) or the value (configuration flag). Without the rules, the
     * {@code fallback}.
     */
    public static String variant(String name, String fallback) {
        return CLIENT.variant(name, fallback);
    }

    /**
     * Runs {@code body} as the user {@code id}: the flags, logs, errors and events inside carry that user
     * and the variant of each flag evaluated. It applies to the thread that runs the body. An error the
     * body throws passes through as it came. In Kotlin: {@code Fita.withUser(id) { ... }}.
     */
    public static void withUser(String id, Runnable body) {
        if (body == null) return;
        CLIENT.withUser(id, () -> {
            body.run();
            return null;
        });
    }

    /**
     * Like {@link #withUser(String, Runnable)}, returning what the body returns. In Kotlin, a bare block
     * goes to the {@code Runnable} version; to return a value, state the type:
     * {@code Fita.withUser(id, Supplier { ... })}.
     */
    public static <T> T withUser(String id, Supplier<T> body) {
        return CLIENT.withUser(id, body);
    }

    /**
     * The task carries the user of the current {@code withUser} (and the flags they have already seen) to
     * the thread that runs it; with {@code sh.fita:fita-tracing}, the trace too. What counts is the moment
     * of the {@code wrap}, not the moment it runs.
     *
     * <pre>{@code
     * Fita.withUser(id, () -> pool.submit(Fita.wrap(() -> charge(order))));
     * }</pre>
     */
    public static Runnable wrap(Runnable task) {
        if (task == null) return null;
        People.Carried carried = CLIENT.people().carry();
        return () -> {
            try {
                carried.call(() -> {
                    task.run();
                    return null;
                });
            } catch (RuntimeException e) {
                throw e;
            } catch (Exception e) {
                // a Runnable does not throw checked exceptions
                throw new java.lang.reflect.UndeclaredThrowableException(e);
            }
        };
    }

    /** Like {@link #wrap(Runnable)}, for a {@code Callable}. An error from the task passes through as it came. */
    public static <T> Callable<T> wrap(Callable<T> task) {
        if (task == null) return null;
        People.Carried carried = CLIENT.people().carry();
        return () -> carried.call(task);
    }

    /** Like {@link #wrap(Runnable)}, for a {@code Supplier}. */
    public static <T> Supplier<T> wrap(Supplier<T> task) {
        if (task == null) return null;
        People.Carried carried = CLIENT.people().carry();
        return () -> {
            try {
                return carried.call(task::get);
            } catch (RuntimeException e) {
                throw e;
            } catch (Exception e) {
                throw new java.lang.reflect.UndeclaredThrowableException(e);
            }
        };
    }

    /**
     * An {@code Executor} that applies {@link #wrap(Runnable)} to each task: whoever submits a task from
     * inside {@code withUser} sends the user along.
     */
    public static Executor wrap(Executor executor) {
        if (executor == null) return null;
        if (executor instanceof ExecutorService) return wrap((ExecutorService) executor);
        return task -> executor.execute(wrap(task));
    }

    /** Like {@link #wrap(Executor)}, for an {@code ExecutorService} ({@code submit}, {@code invokeAll}…). */
    public static ExecutorService wrap(ExecutorService executor) {
        if (executor == null || executor instanceof CarryingExecutor) return executor;
        return new CarryingExecutor(executor);
    }

    /** Waits for the flag rules for up to 1 s. {@code true} if they arrived. */
    public static boolean ready() {
        return CLIENT.ready(1000);
    }

    /** Waits for the flag rules for up to {@code timeoutMillis}. {@code true} if they arrived. */
    public static boolean ready(long timeoutMillis) {
        return CLIENT.ready(timeoutMillis);
    }

    /** Waits for the flag rules for up to {@code timeout}. {@code true} if they arrived. */
    public static boolean ready(Duration timeout) {
        return CLIENT.ready(millis(timeout, 1000));
    }

    /** Sends what is in the queue and waits for up to 2 s. {@code true} if everything was sent. */
    public static boolean flush() {
        return CLIENT.flush(2000);
    }

    /** Sends what is in the queue and waits for up to {@code timeoutMillis}. */
    public static boolean flush(long timeoutMillis) {
        return CLIENT.flush(timeoutMillis);
    }

    /** Sends what is in the queue and waits for up to {@code timeout}. */
    public static boolean flush(Duration timeout) {
        return CLIENT.flush(millis(timeout, 2000));
    }

    /** {@code flush} for up to 2 s, then turns off: after it, calls do nothing. */
    public static boolean close() {
        return CLIENT.close(2000);
    }

    /** {@code flush} for up to {@code timeoutMillis}, then turns off. */
    public static boolean close(long timeoutMillis) {
        return CLIENT.close(timeoutMillis);
    }

    /** {@code flush} for up to {@code timeout}, then turns off. */
    public static boolean close(Duration timeout) {
        return CLIENT.close(millis(timeout, 2000));
    }

    private static long millis(Duration d, long fallback) {
        try {
            return d == null ? fallback : d.toMillis();
        } catch (ArithmeticException e) {
            return Long.MAX_VALUE;
        }
    }
}
