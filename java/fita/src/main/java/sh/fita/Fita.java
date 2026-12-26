package sh.fita;

import java.net.http.HttpClient;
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

    /** A {@code debug} log, with an error in the {@code error} field: its type, message, stack and causes. */
    public static void debug(String message, Throwable error) {
        CLIENT.log("debug", message, error == null ? null : Map.of("error", error));
    }

    /** An {@code info} log. */
    public static void info(String message) {
        CLIENT.log("info", message, null);
    }

    /** An {@code info} log, with fields. */
    public static void info(String message, Map<String, ?> fields) {
        CLIENT.log("info", message, fields);
    }

    /** An {@code info} log, with an error in the {@code error} field: its type, message, stack and causes. */
    public static void info(String message, Throwable error) {
        CLIENT.log("info", message, error == null ? null : Map.of("error", error));
    }

    /** A {@code warn} log. */
    public static void warn(String message) {
        CLIENT.log("warn", message, null);
    }

    /** A {@code warn} log, with fields. */
    public static void warn(String message, Map<String, ?> fields) {
        CLIENT.log("warn", message, fields);
    }

    /** A {@code warn} log, with an error in the {@code error} field: its type, message, stack and causes. */
    public static void warn(String message, Throwable error) {
        CLIENT.log("warn", message, error == null ? null : Map.of("error", error));
    }

    /** An {@code error} log. */
    public static void error(String message) {
        CLIENT.log("error", message, null);
    }

    /** An {@code error} log, with fields. */
    public static void error(String message, Map<String, ?> fields) {
        CLIENT.log("error", message, fields);
    }

    /** An {@code error} log, with an error in the {@code error} field: its type, message, stack and causes. */
    public static void error(String message, Throwable error) {
        CLIENT.log("error", message, error == null ? null : Map.of("error", error));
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
     * Says who the user is, with {@code email}, {@code company} and {@code properties} (a map of text, numbers and
     * booleans). Of the properties, Fita keeps those in {@link FitaOptions#keepProperties}. Inside the same user's
     * {@code withUser}, they also count for the flags.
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
        withUser(id, null, body);
    }

    /**
     * Like {@link #withUser(String, Runnable)}, returning what the body returns. In Kotlin, a bare block
     * goes to the {@code Runnable} version; to return a value, state the type:
     * {@code Fita.withUser(id, Supplier { ... })}.
     */
    public static <T> T withUser(String id, Supplier<T> body) {
        return CLIENT.withUser(id, null, body);
    }

    /**
     * Like {@link #withUser(String, Runnable)}, with what the flag rules use of the user: {@code email},
     * {@code company}, {@code properties} (a map of text, numbers and booleans) and {@code device}. The e-mail also
     * goes with the errors; the rest is not sent.
     */
    public static void withUser(String id, Map<String, ?> traits, Runnable body) {
        if (body == null) return;
        Object unused = CLIENT.withUser(id, traits, () -> {
            body.run();
            return null;
        });
    }

    /**
     * Like {@link #withUser(String, Map, Runnable)}, returning what the body returns. A {@code CompletableFuture} (or
     * another {@code CompletionStage}) that ends with an error later still has this user in it.
     */
    public static <T> T withUser(String id, Map<String, ?> traits, Supplier<T> body) {
        return CLIENT.withUser(id, traits, body);
    }

    /**
     * Runs {@code body} with these fields in every log and in every error inside, on this thread and on those that
     * {@link #wrap(Runnable)} reaches. The fields of a log win over them, and an inner {@code withFields} adds to the
     * outer one.
     *
     * <pre>{@code
     * Fita.withFields(Map.of("order", order.id()), () -> charge(order));
     * }</pre>
     */
    public static void withFields(Map<String, ?> fields, Runnable body) {
        if (body == null) return;
        Object unused = CLIENT.withFields(fields, () -> {
            body.run();
            return null;
        });
    }

    /** Like {@link #withFields(Map, Runnable)}, returning what the body returns. */
    public static <T> T withFields(Map<String, ?> fields, Supplier<T> body) {
        return CLIENT.withFields(fields, body);
    }

    /**
     * Runs {@code body} inside a span of the current trace. It takes tracing ({@code sh.fita:fita-tracing}); without it,
     * only the body runs. An error that comes out marks the span, and passes through as it came.
     */
    public static void span(String name, Runnable body) {
        span(name, null, body);
    }

    /**
     * Like {@link #span(String, Runnable)}, returning what the body returns. With a {@code CompletableFuture} (or
     * another {@code CompletionStage}), the span ends when it ends. What only runs later, when someone asks (a
     * {@code Stream}, a {@code Mono}), is not run here, and is outside the span.
     */
    public static <T> T span(String name, Supplier<T> body) {
        return CLIENT.span(name, null, body);
    }

    /** Like {@link #span(String, Runnable)}, with attributes: text, a number, a boolean or a list of them. */
    public static void span(String name, Map<String, ?> attributes, Runnable body) {
        if (body == null) return;
        Object unused = CLIENT.span(name, attributes, () -> {
            body.run();
            return null;
        });
    }

    /** Like {@link #span(String, Supplier)}, with attributes. */
    public static <T> T span(String name, Map<String, ?> attributes, Supplier<T> body) {
        return CLIENT.span(name, attributes, body);
    }

    /**
     * Says a scheduled job ran, to the heartbeat with this slug in Monitors. The heartbeat has to accept the project's
     * key, an option in it that is off by default.
     */
    public static void heartbeat(String slug) {
        CLIENT.heartbeat(slug, HeartbeatStatus.OK, null);
    }

    /** Says how the job went. */
    public static void heartbeat(String slug, HeartbeatStatus status) {
        CLIENT.heartbeat(slug, status, null);
    }

    /** Says how the job went and how long it took. */
    public static void heartbeat(String slug, HeartbeatStatus status, Duration took) {
        CLIENT.heartbeat(slug, status, took == null ? null : (Double) (double) millis(took, 0));
    }

    /**
     * Runs a job and says it ran, with how long it took, or that it failed, if an error comes out of it (which passes
     * through as it came). It does not send the error: use {@link #captureError(Throwable)}.
     *
     * <pre>{@code
     * Fita.withHeartbeat("nightly-backup", () -> backup.run());
     * }</pre>
     */
    public static void withHeartbeat(String slug, Runnable job) {
        if (job == null) return;
        Object unused = CLIENT.withHeartbeat(slug, () -> {
            job.run();
            return null;
        });
    }

    /**
     * Like {@link #withHeartbeat(String, Runnable)}, returning what the job returns. A {@code CompletableFuture} (or
     * another {@code CompletionStage}) counts when it ends. What has not run yet (a {@code Stream}, a {@code Mono}) and
     * a plain {@code Future} say nothing to Fita, with a warning: nobody could tell whether the job ran.
     */
    public static <T> T withHeartbeat(String slug, Supplier<T> job) {
        return CLIENT.withHeartbeat(slug, job);
    }

    /**
     * Every flag decided for the user of this thread, by name, each with its {@code variant} and {@code value}: for the
     * app's own server code. It does not count as the user having seen them.
     */
    public static Map<String, Map<String, String>> getAllFlags() {
        return CLIENT.flags(false);
    }

    /**
     * The flags marked for the browser in Fita, decided for the user of this thread, for the {@code bootstrap} of the
     * browser's SDK: the page starts with them, without a request. Write it in the page with
     * {@link #toHtmlJson(Object)}.
     */
    public static Map<String, Map<String, String>> getBrowserFlags() {
        return CLIENT.flags(true);
    }

    /**
     * A value as JSON that can go inside the page's HTML, in a {@code <script>}: nothing in it closes the tag.
     *
     * <pre>{@code
     * "<script>window.flags = " + Fita.toHtmlJson(Fita.getBrowserFlags()) + "</script>"
     * }</pre>
     */
    public static String toHtmlJson(Object value) {
        return HtmlJson.of(value);
    }

    /**
     * The task carries the user of the current {@code withUser} (and the flags they have already seen), the
     * fields of {@code withFields} and the steps of the request to the thread that runs it; with {@code sh.fita:fita-tracing}, the trace too. What counts is the moment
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
            } catch (Exception e) {
                throw Client.<RuntimeException>same(e);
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
            } catch (Exception e) {
                throw Client.<RuntimeException>same(e);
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

    /**
     * An {@code HttpClient} whose calls go as steps of the request with its error ({@link FitaOptions#breadcrumbs}).
     * With {@code sh.fita:fita-tracing} and an instrumented client, or with the clients of Spring in the starter, the
     * calls are already there.
     */
    public static HttpClient wrap(HttpClient client) {
        return client == null || client instanceof SteppingHttpClient ? client : new SteppingHttpClient(client, CLIENT);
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
