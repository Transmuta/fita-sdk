package sh.fita;

import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CountDownLatch;

/**
 * The client's metrics: the period of each send, with the app's, the requests' and the process's. The adding
 * up is done by {@link Metrics}.
 */
final class Meter {
    private static final int POINTS_PER_ITEM = 500;

    private final Config config;
    private final Lanes lanes;
    private final Outbox outbox;
    private final Guard guard;
    private final Metrics metrics;
    private final Object lock = new Object();
    private final JvmMetrics jvm; // null: in a function, or with only the app's
    private long periodStart = System.currentTimeMillis();
    private boolean lastRead;

    Meter(Config config, Lanes lanes, Outbox outbox, Guard guard) {
        this.config = config;
        this.lanes = lanes;
        this.outbox = outbox;
        this.guard = guard;
        metrics = new Metrics(config.policy, guard::warn);
        jvm = processMetrics();
    }

    private JvmMetrics processMetrics() {
        // in a function, the process freezes between calls, and its numbers say nothing
        if (!measuresRequests() || config.serverless) return null;
        try {
            return new JvmMetrics(metrics::record);
        } catch (Throwable e) {
            guard.warn("internal:metrics", "process metrics did not turn on, the app carries on: " + e);
            return null;
        }
    }

    /** Sends every {@code intervalMs}, until {@code stop}. */
    void start(long intervalMs, CountDownLatch stop) {
        Threads.repeat("fita-metrics", stop, intervalMs, () -> {
            guard.run("metrics", () -> send(true));
            return intervalMs;
        });
    }

    void stop() {
        if (jvm != null) jvm.stop();
    }

    void record(String name, Number value, Map<String, ?> labels, MetricType type, String unit) {
        metrics.record(name, value, labels, type, unit);
    }

    boolean measuresRequests() {
        return config.metrics == Metrics.Mode.ALL;
    }

    /** A request the app received, measured by an integration. */
    void request(String method, String route, Integer status, double seconds) {
        metrics.record("http.server.request.duration", seconds, Metrics.requestLabels(method, route, status), MetricType.HISTOGRAM, "s");
    }

    /**
     * Closes the period: one point per series, in a single request. {@code process}: also reads the process's
     * numbers. The app's {@code flush} does not read them: in a function that calls it on every request, they
     * would be sent on each one.
     */
    void send(boolean process) {
        synchronized (lock) {
            if (process && jvm != null) readProcess();
            List<Metrics.Point> points = metrics.drain();
            long start = periodStart;
            periodStart = System.currentTimeMillis();
            if (points.isEmpty()) return;
            if (config.dryRun) {
                outbox.notSent(points.size() + " metrics");
                return;
            }
            Map<String, String> resource = new LinkedHashMap<>();
            resource.put("service.name", config.service);
            resource.put("deployment.environment.name", config.env);
            resource.put("service.version", config.release);
            // in a function, each instance has a name, and each would be a series
            resource.put("host.name", config.serverless ? null : config.serverName);
            for (int i = 0; i < points.size(); i += POINTS_PER_ITEM) {
                List<Metrics.Point> part = points.subList(i, Math.min(points.size(), i + POINTS_PER_ITEM));
                lanes.push(Lanes.METRICS, Json.writeBytes(MetricsOtlp.resourceMetrics(part, resource, start, periodStart)), 1);
            }
        }
    }

    // what the JVM does not let us read does not hold back the app's metrics
    private void readProcess() {
        try {
            jvm.read();
        } catch (Throwable e) {
            guard.warn("internal:metrics", "process metrics were not read, the app carries on: " + e);
        }
    }

    /** The last send, on {@code close} or at the end of the process: the process is read only once. */
    void sendLast() {
        boolean first;
        synchronized (lock) {
            first = !lastRead;
            lastRead = true;
        }
        send(first);
    }
}
