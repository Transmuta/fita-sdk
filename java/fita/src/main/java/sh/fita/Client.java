package sh.fita;

import java.io.PrintStream;
import java.util.ArrayDeque;
import java.util.Deque;
import java.util.Map;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.atomic.AtomicInteger;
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
    private final Guard guard;
    private final Function<String, String> environment;
    private final long metricsIntervalMs;
    private final People people = new People();
    // how many library logs (Logback, Log4j2) are on; they can turn on before init
    private final AtomicInteger logLibraries = new AtomicInteger();

    // opened by close: whatever runs periodically stops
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
        logs = new Logs(c, outbox, people);
        capture = new Capture(c, outbox, people);
        analytics = new Analytics(outbox, people);
        rules = new FlagRules(c, transport, guard, stop);
        decisions = new Decisions(rules, new Cohorts(c, transport, stop), people, analytics);
        config = c;

        cleanups.push(TracingSink.install(c, lanes, outbox, guard));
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
                        capture(error, null, false, "UncaughtExceptionHandler");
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
        if (config == null) return;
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
        return guard.call("captureError", null, () -> capture(error, fields, true, "generic"));
    }

    /** An error nobody handled that an integration caught: sent only once. */
    String captureUnhandled(Throwable error, String mechanism, Map<String, ?> fields) {
        return guard.call("captureError", null, () -> capture(error, fields, false, mechanism == null ? "generic" : mechanism));
    }

    private String capture(Throwable error, Map<String, ?> fields, boolean handled, String mechanism) {
        return config == null || error == null ? null : capture.send(error, fields, handled, mechanism);
    }

    // ----- analytics and flags -----

    void identify(String id, Map<String, ?> traits) {
        if (config != null) guard.run("identify", () -> analytics.identify(id, traits));
    }

    void track(String event, Map<String, ?> properties) {
        if (config != null) guard.run("track", () -> analytics.track(event, properties));
    }

    boolean flag(String name, boolean fallback) {
        Decisions d = decisions;
        return d == null ? fallback : guard.call("flag", fallback, () -> d.flag(name, fallback));
    }

    String variant(String name, String fallback) {
        Decisions d = decisions;
        return d == null ? fallback : guard.call("variant", fallback, () -> d.variant(name, fallback));
    }

    boolean ready(long timeoutMs) {
        FlagRules r = rules;
        return r != null && r.ready(timeoutMs);
    }

    // ----- metrics -----

    void metric(String name, Number value, Map<String, ?> labels, MetricType type, String unit) {
        Meter m = meter;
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
    <T> T withUser(String id, Supplier<T> body) {
        return body == null ? null : people.withUser(id, body);
    }
}
