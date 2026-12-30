package sh.fita;

import java.io.PrintStream;
import java.util.ArrayDeque;
import java.util.Deque;
import java.util.Map;
import java.util.TreeMap;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.function.Consumer;
import java.util.function.Function;
import java.util.function.Supplier;

/**
 * A Fita client, speaking contract 1. {@link Fita} exposes the functions of a single one; the tests create
 * their own. This class holds the life cycle ({@code init}, {@code flush} and {@code close}) and the entry of
 * each call; the work is done by the parts {@code init} assembles ({@link Logs}, {@link Capture},
 * {@link Analytics}, {@link Decisions}, {@link Meter}, {@link Lanes}).
 *
 * <p>The rules that hold for everything here:
 *
 * <ul>
 *   <li><b>it never takes the app down.</b> Every public call swallows its own error ({@link Guard}). With
 *       Fita down, the app carries on as usual, and flags answer the {@code fallback} or the last stored rule;
 *   <li><b>nothing leaves without going through redaction</b> ({@link Redact}), which runs after
 *       {@code beforeSend}: not even the app's code can send a password by accident;
 *   <li><b>the key only travels over HTTPS</b> and in the header, never in the URL.
 * </ul>
 */
final class Client {
    private static final int MAX_SPAN_NAME = 200;

    private final Guard guard;
    private final Function<String, String> environment;
    private final long metricsIntervalMs;
    private final People people = new People();
    // how many library logs (Logback, Log4j2) are on; they can turn on before init
    private final AtomicInteger logLibraries = new AtomicInteger();

    // opened by close: whatever runs periodically stops
    // one warning for the app that uses the SDK before turning it on
    private final AtomicBoolean early = new AtomicBoolean();
    private final CountDownLatch stop = new CountDownLatch(1);
    // what to undo on close, from last to first
    private final Deque<Runnable> cleanups = new ArrayDeque<>();
    private volatile boolean initialized;
    private boolean closed;

    // Null while the SDK is off. It is the last thing init writes and the first thing each call reads: whoever sees
    // it also sees logs, capture and analytics.
    private volatile Config config;
    private Logs logs;
    private Capture capture;
    private Analytics analytics;
    private Heartbeats heartbeats;
    // these remain valid after close: flags decide with the last rules, and a flush still sends what was left in
    // the queue
    private volatile FlagRules rules;
    private volatile Decisions decisions;
    private volatile Lanes lanes;
    private Transport transport;
    private volatile Meter meter; // also null with metrics off

    /** {@code stderr}: where warnings go ({@code null}, the process's); {@code environment}: the variables. */
    Client(PrintStream stderr, Function<String, String> environment) {
        this(stderr, environment, Metrics.INTERVAL_MS);
    }

    Client(PrintStream stderr, Function<String, String> environment, long metricsIntervalMs) {
        this.guard = new Guard(stderr);
        this.environment = environment != null ? environment : System::getenv;
        this.metricsIntervalMs = metricsIntervalMs;
    }

    // ----- turning on -----

    void init(FitaOptions options) {
        guard.run("init", () -> start(options != null ? options : new FitaOptions()));
    }

    private synchronized void start(FitaOptions o) {
        if (initialized || closed) {
            guard.warn("init:twice", "Fita.init was called again; the first configuration stands.");
            return;
        }
        initialized = true;
        Config c = Config.read(o, environment, guard);
        if (c == null) return;
        transport = new Transport();
        lanes = new Lanes(c, transport, guard);
        Outbox outbox = new Outbox(c, lanes, guard);
        logs = new Logs(c, outbox, people, guard);
        capture = new Capture(c, outbox, people);
        analytics = new Analytics(c, outbox, people, guard);
        heartbeats = new Heartbeats(c, outbox, guard);
        rules = new FlagRules(c, transport, guard, stop);
        decisions = new Decisions(rules, new Cohorts(c, transport, stop), people, analytics, guard);
        config = c;
        Errors.policy = c.policy;

        cleanups.push(TracingSink.install(c, lanes, outbox, people, guard));
        if (o.julBridge) cleanups.push(JulBridge.install(guard, logs, () -> logLibraries.get() > 0));
        hookProcess(o.captureUncaught, o.flushOnExit);
        if (!c.dryRun) rules.start();
        if (c.metrics != Metrics.Mode.OFF) {
            Meter m = new Meter(c, lanes, outbox, guard);
            cleanups.push(m::stop);
            m.start(metricsIntervalMs, stop);
            meter = m;
        }
    }

    private void hookProcess(boolean captureUncaught, boolean flushOnExit) {
        if (captureUncaught) {
            cleanups.push(ProcessHooks.onUncaught(
                    error -> guard.run("uncaught", () -> {
                        if (error != null) capture(error, null, new Capture.How("UncaughtExceptionHandler", false, null, null));
                        lanes.requestFlush();
                    }),
                    () -> {
                        // without the exit hook, nobody else would wait for the request. The process may go on (an
                        // error in one thread does not take the others down)
                        if (!flushOnExit) guard.run("uncaught", () -> flushAll(lanes.exitWaitMs(), false));
                    }));
        }
        if (flushOnExit) {
            Runnable off = ProcessHooks.onExit(() -> {
                if (config != null) guard.run("exit", () -> flushAll(lanes.exitWaitMs(), true));
                transport.stop();
            });
            // with a request still in flight, the end of the process is what shuts the network down
            cleanups.push(() -> {
                if (transport.stopped()) off.run();
            });
        }
    }

    boolean initialized() {
        return initialized;
    }

    /** Is the SDK off? Says so once, if it is because {@code init} has not run yet. */
    private boolean off(String what) {
        if (config != null) return false;
        if (!initialized && !early.getAndSet(true) && !"false".equals(environment.apply("FITA_ENABLED"))) {
            guard.warn("early", "Fita." + what + " was used before Fita.init: until it runs, nothing is sent and flags answer the "
                    + "fallback. Call Fita.init first, when the app starts.");
        }
        return true;
    }

    /** Is the SDK on (it has a key, and was neither turned off nor closed)? */
    boolean isActive() {
        return config != null;
    }

    // ----- sending and turning off -----

    boolean flush(long timeoutMs) {
        return flush(timeoutMs, false);
    }

    private boolean flush(long timeoutMs, boolean last) {
        return guard.call("flush", false, () -> flushAll(timeoutMs, last));
    }

    // last: the process (or the SDK) is ending, and its numbers are sent one last time
    private boolean flushAll(long timeoutMs, boolean last) {
        long started = System.nanoTime();
        long deadline = started + Math.max(0, timeoutMs) * 1_000_000L;
        Meter m = meter;
        try {
            if (m != null && last) m.sendLast();
            else if (m != null) m.send(false);
        } catch (Throwable e) {
            guard.warn("internal:metrics", "internal error in metrics, the app carries on: " + e);
        }
        Logs pending = logs;
        if (pending != null) pending.drainBurst();
        // the spans that were waiting for init enter the queue first
        Bridge.flushTracing();
        Lanes l = lanes;
        return l == null || l.flush(started, deadline);
    }

    synchronized boolean close(long timeoutMs) {
        if (closed) return true;
        boolean done = flush(timeoutMs, true);
        closed = true;
        meter = null;
        if (decisions != null) decisions.close();
        if (lanes != null) lanes.close();
        stop.countDown();
        // with a request in flight, the network stays up until the end of the process
        if (done && transport != null) transport.stop();
        while (!cleanups.isEmpty()) {
            try {
                cleanups.pop().run();
            } catch (Throwable e) {
                // keep cleaning up
            }
        }
        config = null;
        return done;
    }

    /** How long the end of the process still waits for the requests. */
    long exitWaitMs() {
        return lanes.exitWaitMs();
    }

    // ----- logs and errors -----

    void log(String level, String message, Map<String, ?> fields) {
        if (off(level)) return;
        guard.run(level, () -> logs.write(level, message, fields, null, System.currentTimeMillis()));
    }

    /** A log from the app's logging, through an integration. What the SDK itself writes does not go back to Fita. */
    void fromLogger(String level, String message, Map<String, ?> fields, String logger, long when, Throwable thrown) {
        if (config == null || Logs.ours(logger)) return;
        guard.run("logging", () -> logs.fromLibrary(level, message == null ? "" : message, fields, logger, when, thrown));
    }

    /** A library log turned on ({@code true}) or off. */
    void logLibrary(boolean on) {
        logLibraries.updateAndGet(n -> Math.max(0, n + (on ? 1 : -1)));
    }

    String captureError(Throwable error, Map<String, ?> fields) {
        if (off("captureError")) return null;
        return guard.call("captureError", null, () -> capture(error, fields, new Capture.How("generic", true, null, null)));
    }

    /** An error nobody handled that an integration caught: sent only once. */
    String captureUnhandled(Throwable error, String mechanism, Map<String, ?> fields) {
        return captureUnhandled(error, mechanism, fields, null, null);
    }

    /** {@code method} and {@code route}: the request it broke, with the route's template, never the address. */
    String captureUnhandled(Throwable error, String mechanism, Map<String, ?> fields, String method, String route) {
        if (error == null) return null;
        return guard.call("captureError", null, () -> capture(error, fields, new Capture.How(mechanism, false, method, route)));
    }

    private String capture(Throwable error, Map<String, ?> fields, Capture.How how) {
        return config == null ? null : capture.send(error, fields, how);
    }

    // ----- spans and heartbeats -----

    /** Runs {@code body} inside a span; without tracing, runs it just the same. */
    <T> T span(String name, Map<String, ?> attributes, Supplier<T> body) {
        if (body == null) return null;
        Bridge.OpenSpan span = openSpan(name, attributes);
        if (span == null) return body.get();
        T result;
        try {
            result = Bridge.within(span.context, body::get);
        } catch (Throwable e) {
            span.end(e);
            throw Client.<RuntimeException>same(e);
        }
        return Following.follow(result, span::end);
    }

    static Bridge.OpenSpan openSpan(String name, Map<String, ?> attributes) {
        return Bridge.span(Text.cut(name == null || name.isEmpty() ? "span" : name, MAX_SPAN_NAME), Fields.copy(attributes));
    }

    void heartbeat(String slug, HeartbeatStatus status, Double millis) {
        if (!off("heartbeat")) guard.run("heartbeat", () -> heartbeats.send(slug, status, millis));
    }

    /** Runs a job and says it ran, or that it failed. An error from the job passes through as it came. */
    <T> T withHeartbeat(String slug, Supplier<T> job) {
        if (job == null) return null;
        long started = System.nanoTime();
        T result;
        try {
            result = job.get();
        } catch (Throwable e) {
            ended(slug, started, e);
            throw e;
        }
        if (Following.unknownEnd(result)) {
            // "it ran" about what has not run yet would silence the alert the heartbeat is for
            guard.warn("heartbeat:lazy", "withHeartbeat got a " + result.getClass().getSimpleName() + ", whose end it cannot see: "
                    + "nothing was sent for " + slug + ". Finish the work inside the job, or return a CompletionStage.");
            return result;
        }
        return Following.follow(result, error -> ended(slug, started, error));
    }

    private void ended(String slug, long started, Throwable error) {
        heartbeat(slug, error == null ? HeartbeatStatus.OK : HeartbeatStatus.ERROR, (System.nanoTime() - started) / 1e6);
    }

    /** The same error, for a {@code throw} in a method that does not declare it: a Kotlin body throws anything. */
    @SuppressWarnings({"unchecked", "TypeParameterUnusedInFormals"})
    static <E extends Throwable> E same(Throwable error) throws E {
        throw (E) error;
    }

    // ----- analytics and flags -----

    void identify(String id, Map<String, ?> traits) {
        if (!off("identify")) guard.run("identify", () -> analytics.identify(id, traits));
    }

    void track(String event, Map<String, ?> properties) {
        if (!off("track")) guard.run("track", () -> analytics.track(event, properties));
    }

    boolean flag(String name, boolean fallback) {
        Decisions d = decisions;
        if (d == null) off("flag");
        return d == null ? fallback : guard.call("flag", fallback, () -> d.flag(name, fallback));
    }

    String variant(String name, String fallback) {
        Decisions d = decisions;
        if (d == null) off("variant");
        return d == null ? fallback : guard.call("variant", fallback, () -> d.variant(name, fallback));
    }

    /** Every flag, decided for the user of this thread; {@code browser}: only those the browser may see. */
    Map<String, Map<String, String>> flags(boolean browser) {
        String name = browser ? "getBrowserFlags" : "getAllFlags";
        Decisions d = decisions;
        if (d == null) off(name);
        Map<String, Map<String, String>> none = new TreeMap<>();
        return d == null ? none : guard.call(name, none, () -> d.all(browser));
    }

    boolean ready(long timeoutMs) {
        FlagRules r = rules;
        return r != null && r.ready(timeoutMs);
    }

    // ----- metrics -----

    void metric(String name, Number value, Map<String, ?> labels, MetricType type, String unit) {
        Meter m = meter;
        if (m == null) off("metric");
        if (m != null) guard.run("metric", () -> m.record(name, value, labels, type, unit));
    }

    /** Should the integrations measure requests? */
    boolean measuresRequests() {
        Meter m = meter;
        return m != null && m.measuresRequests();
    }

    /** A request the app received, measured by an integration. */
    void request(String method, String route, Integer status, double seconds) {
        Meter m = meter;
        if (m != null && m.measuresRequests()) guard.run("metrics", () -> m.request(method, route, status, seconds));
    }

    // ----- the user -----

    /** Who the user of each thread is. */
    People people() {
        return people;
    }

    /** Runs {@code body} as the user {@code id}. An error from the app passes through as it came. */
    <T> T withUser(String id, Map<String, ?> traits, Supplier<T> body) {
        return body == null ? null : people.withUser(id, traits, body);
    }

    /** Runs {@code body} with the fields in every log and error inside. */
    <T> T withFields(Map<String, ?> fields, Supplier<T> body) {
        return body == null ? null : people.withFields(fields, body);
    }

    // ----- the calls the app makes -----

    /** Is the request routine (the health probe, a static file)? With the SDK off, nothing is. */
    boolean isRoutine(String method, String path) {
        Config c = config;
        return c != null && c.routine.covers(method, path);
    }

    /** Does the {@code traceparent} go to this address? */
    boolean isTarget(String url) {
        Config c = config;
        return c != null && Address.isTarget(url, c.targets);
    }

    /** See {@link Steps#begin}. */
    Consumer<Object[]> step() {
        Config c = config;
        return c == null ? null : Steps.begin(c, people);
    }
}
