package sh.fita;

import java.util.ArrayList;
import java.util.Collections;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.TreeMap;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.DoubleAdder;
import java.util.concurrent.atomic.LongAdder;
import java.util.function.BiConsumer;
import java.util.function.Consumer;
import java.util.function.LongSupplier;

/**
 * The SDK's metrics ({@code contract/metrics.json}): {@code Fita.metric} and the automatic ones add up
 * here, in the process, and once a minute one point per series is sent, not one per call.
 *
 * <p><b>The sum is sent as a delta</b> (what happened in the period), not as the total since the process
 * started: with several processes of the same service on the same machine, their totals would fight in the
 * same series.
 *
 * <p><b>The series cap is per process.</b> A label that changes on every request would make one series per
 * call: past the cap, the count adds up in a single series, with {@code otel.metric.overflow}, and the SDK
 * warns which metric it is.
 *
 * <p><b>Many threads at the same time.</b> A call for a known series takes no lock: it reads a
 * {@code ConcurrentHashMap} and adds to a {@code LongAdder} or {@code DoubleAdder}, which splits the sum
 * among the threads that compete. The lock is only used to create a series and to close the period. Closing
 * resets each sum with an atomic swap: a call that arrives in the middle lands in this period or in the next
 * one, and none is lost.
 */
final class Metrics {
    static final long INTERVAL_MS = 60_000;
    static final long FORGET_MS = 24 * 3_600_000L;
    static final int MAX_LABELS = 20;
    static final int MAX_NAME = 200;
    static final int MAX_LABEL_NAME = 100;
    static final int MAX_LABEL_VALUE = 200;
    private static final int MAX_UNIT = 63;
    // how many different calls the redaction shortcut remembers in a period, and the size of each one
    private static final int MAX_SEEN = 5000;
    private static final int MAX_SHORTCUT = 4096;

    /** What is on: everything, only {@code Fita.metric}'s or nothing. */
    enum Mode { ALL, APP, OFF }

    /** The process's caps. */
    static final class Limits {
        static final Limits DEFAULT = new Limits(1000, 500, 2000);
        final int names;
        final int seriesPerMetric;
        final int series;

        Limits(int names, int seriesPerMetric, int series) {
            this.names = names;
            this.seriesPerMetric = seriesPerMetric;
            this.series = series;
        }
    }

    // The buckets, by unit: the same in every language, because Fita adds up the series bucket by bucket.
    private static final double[] SECONDS = {0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.25, 0.5, 0.75, 1, 2.5, 5, 7.5, 10};
    private static final double[] BYTES = {
        1024, 4096, 16384, 65536, 262144, 1048576, 4194304, 16777216, 67108864, 268435456, 1073741824
    };
    private static final double[] OTHERS = {0, 5, 10, 25, 50, 75, 100, 250, 500, 750, 1000, 2500, 5000, 7500, 10000};

    static double[] bounds(String unit) {
        return "s".equals(unit) ? SECONDS : "By".equals(unit) ? BYTES : OTHERS;
    }

    private static final Map<String, String> OVERFLOW = Map.of("otel.metric.overflow", "true");
    private static final Set<String> METHODS =
            Set.of("GET", "HEAD", "POST", "PUT", "DELETE", "CONNECT", "OPTIONS", "TRACE", "PATCH");

    /** The point of a series in a period. In a histogram, {@code value} is the sum. */
    static final class Point {
        final String name;
        final MetricType type;
        final String unit;
        final Map<String, String> labels;
        final double value;
        final long count;
        final long[] counts;
        final double[] bounds;

        Point(Metric metric, Map<String, String> labels, double value, long count, long[] counts, double[] bounds) {
            this.name = metric.name;
            this.type = metric.type;
            this.unit = metric.unit;
            this.labels = labels;
            this.value = value;
            this.count = count;
            this.counts = counts;
            this.bounds = bounds;
        }
    }

    static final class Metric {
        final String name;
        final MetricType type;
        volatile String unit = "";
        int known; // how many series with labels it has; under the lock

        Metric(String name, MetricType type) {
            this.name = name;
            this.type = type;
        }
    }

    private static final class Buckets {
        final double[] bounds;
        final LongAdder[] counts;

        Buckets(double[] bounds) {
            this.bounds = bounds;
            this.counts = new LongAdder[bounds.length + 1];
            for (int i = 0; i < counts.length; i++) counts[i] = new LongAdder();
        }
    }

    private static final class Series {
        final Metric metric;
        final Map<String, String> labels;
        final boolean counted; // counts towards the cap?
        private final DoubleAdder sum = new DoubleAdder();
        private volatile double last;
        private volatile Buckets buckets;
        private volatile boolean touched;
        volatile boolean gone;

        Series(Metric metric, Map<String, String> labels, boolean counted) {
            this.metric = metric;
            this.labels = labels;
            this.counted = counted;
        }

        // The mark always comes after the sum, and the bucket count after its sum: whoever closes the period
        // reads in the opposite order, and what it did not see now is sent in the next one.
        void add(double value) {
            if (metric.type == MetricType.GAUGE) {
                last = value;
            } else {
                sum.add(value);
                if (metric.type == MetricType.HISTOGRAM) {
                    Buckets b = buckets();
                    int i = 0;
                    while (i < b.bounds.length && value > b.bounds[i]) i++;
                    b.counts[i].increment();
                }
            }
            if (!touched) touched = true;
        }

        private Buckets buckets() {
            Buckets b = buckets;
            if (b != null) return b;
            synchronized (this) {
                if (buckets == null) buckets = new Buckets(Metrics.bounds(metric.unit));
                return buckets;
            }
        }

        /** The period's point, which starts over; {@code null} if the series had no call. */
        @SuppressWarnings("ReferenceEquality") // the buckets are three fixed lists: the object says which
        Point take() {
            if (!touched) return null;
            touched = false;
            if (metric.type == MetricType.GAUGE) return new Point(metric, labels, last, 0, null, null);
            if (metric.type == MetricType.COUNTER) return new Point(metric, labels, sum.sumThenReset(), 0, null, null);
            Buckets b = buckets;
            long[] counts = new long[b.counts.length];
            long count = 0;
            for (int i = 0; i < counts.length; i++) {
                counts[i] = b.counts[i].sumThenReset();
                count += counts[i];
            }
            // the unit was only given after the first call: the next period already uses its buckets
            if (b.bounds != Metrics.bounds(metric.unit)) buckets = null;
            return count == 0 ? null : new Point(metric, labels, sum.sumThenReset(), count, counts, b.bounds);
        }
    }

    // a call that does not get in (a name or a gauge past the cap), so the shortcut remembers it too
    private static final Series REFUSED = new Series(new Metric("", MetricType.GAUGE), OVERFLOW, false);

    private final Redact.Policy policy;
    private final BiConsumer<String, String> warn;
    private final Limits limits;
    private final LongSupplier clock;
    private final Object lock = new Object();
    private final Map<String, Metric> metrics = new ConcurrentHashMap<>();
    private final Map<String, Series> series = new ConcurrentHashMap<>();
    // the call as it came -> its series, so that a repeated one is not redacted again
    private final ConcurrentHashMap<String, Series> seen = new ConcurrentHashMap<>();
    private int known;
    private long knownSince;

    Metrics(Redact.Policy policy, BiConsumer<String, String> warn) {
        this(policy, warn, Limits.DEFAULT, System::currentTimeMillis);
    }

    Metrics(Redact.Policy policy, BiConsumer<String, String> warn, Limits limits, LongSupplier clock) {
        this.policy = policy;
        this.warn = warn;
        this.limits = limits;
        this.clock = clock;
        this.knownSince = clock.getAsLong();
    }

    void record(String name, Number number, Map<String, ?> labels, MetricType type, String unit) {
        if (name == null || name.isBlank()) return;
        double value = number == null ? Double.NaN : number.doubleValue();
        if (!Double.isFinite(value)) {
            warn.accept("metric:value", "the metric \"" + Text.cut(name, 60) + "\" has no number, and was not sent.");
            return;
        }
        Map<String, ?> raw = labels == null ? Collections.emptyMap() : labels;
        String shortcut = shortcut(name, raw);
        Series s = seen.get(shortcut);
        if (s == null || s.gone) {
            s = find(name, raw, type);
            if (shortcut.length() <= MAX_SHORTCUT && seen.size() < MAX_SEEN) seen.put(shortcut, s);
        }
        if (s == REFUSED) return;
        Metric metric = s.metric;
        if (type != null && type != metric.type) {
            warn.accept("metric:type:" + metric.name, "the metric \"" + metric.name + "\" is a " + metric.type
                    + ", and a call asked for " + type + ": " + metric.type + " stands.");
        }
        if (unit != null && !unit.isEmpty() && metric.unit.isEmpty()) {
            synchronized (metric) {
                if (metric.unit.isEmpty()) metric.unit = Text.cut(unit, MAX_UNIT);
            }
        }
        if (value < 0 && metric.type != MetricType.GAUGE) {
            warn.accept("metric:negative:" + metric.name, "the metric \"" + metric.name + "\" (" + metric.type
                    + ") does not accept a negative value: the call was not sent.");
            return;
        }
        s.add(value);
    }

    /** The period's points, one per series, and the period starts over. */
    List<Point> drain() {
        List<Point> points = new ArrayList<>();
        synchronized (lock) {
            long now = clock.getAsLong();
            // Every 24 h, an idle series leaves the count and the memory, and makes room; one still in use stays.
            boolean forget = now - knownSince >= FORGET_MS;
            if (forget) knownSince = now;
            for (Iterator<Series> it = series.values().iterator(); it.hasNext(); ) {
                Series s = it.next();
                Point p = s.take();
                if (p != null) {
                    points.add(p);
                } else if (forget) {
                    it.remove();
                    s.gone = true;
                    if (s.counted) {
                        s.metric.known--;
                        known--;
                    }
                }
            }
            seen.clear();
        }
        return points;
    }

    // the series of a call, already redacted and within the caps, or REFUSED
    private Series find(String rawName, Map<String, ?> raw, MetricType type) {
        String name = Text.cut(Redact.redactText(rawName.strip(), policy), MAX_NAME);
        Metric metric = metrics.get(name);
        if (metric == null) {
            synchronized (lock) {
                metric = metrics.get(name);
                if (metric == null && metrics.size() < limits.names) {
                    metric = new Metric(name, type == null ? MetricType.GAUGE : type);
                    metrics.put(name, metric);
                }
            }
            if (metric == null) {
                warn.accept("metric:names", "more than " + limits.names + " metric names in this process: \""
                        + Text.cut(name, 60) + "\" was not sent. What changes on each call cannot go in the name.");
                return REFUSED;
            }
        }
        Map<String, String> labels = clean(raw);
        String key = shortcut(name, labels);
        Series s = series.get(key);
        if (s != null) return s;
        synchronized (lock) {
            s = series.get(key);
            if (s != null) return s;
            boolean counted = !labels.isEmpty();
            if (!counted || (metric.known < limits.seriesPerMetric && known < limits.series)) {
                if (counted) {
                    metric.known++;
                    known++;
                }
                s = new Series(metric, labels, counted);
                series.put(key, s);
                return s;
            }
        }
        boolean gauge = metric.type == MetricType.GAUGE;
        warn.accept("metric:series:" + name, "the metric \"" + name + "\" went past the cap of label combinations "
                + "in this process: " + (gauge ? "new ones are not sent" : "new ones add up in a single row")
                + ". Remove the label that changes on every request.");
        if (gauge) return REFUSED;
        Metric m = metric;
        return series.computeIfAbsent(shortcut(name, OVERFLOW), k -> new Series(m, OVERFLOW, false));
    }

    private Map<String, String> clean(Map<String, ?> raw) {
        if (raw.isEmpty()) return Collections.emptyMap();
        Map<String, String> sorted = new TreeMap<>();
        for (Map.Entry<String, ?> e : raw.entrySet()) {
            String name = e.getKey();
            String value = labelText(e.getValue());
            if (name == null || name.isEmpty() || value == null) continue;
            // the number is already text here: a CPF given as a number is hidden like a written one
            value = policy.isSecretName(name) ? Redact.REDACTED : Redact.redactText(value, policy);
            sorted.put(Text.cut(Redact.redactText(name, policy), MAX_LABEL_NAME), Text.cut(value, MAX_LABEL_VALUE));
        }
        Map<String, String> out = new LinkedHashMap<>();
        for (Map.Entry<String, String> e : sorted.entrySet()) {
            if (out.size() == MAX_LABELS) break;
            out.put(e.getKey(), e.getValue());
        }
        return Collections.unmodifiableMap(out);
    }

    // A label is text, a number, a boolean or the name of an enum; null, lists and objects are left out.
    private static String labelText(Object v) {
        if (v instanceof CharSequence || v instanceof Character || v instanceof Boolean) return readable(v);
        if (v instanceof Enum) return ((Enum<?>) v).name();
        if (v instanceof Double || v instanceof Float) {
            // 3.0 is the same label as 3, as in the other languages
            double d = ((Number) v).doubleValue();
            return d == Math.rint(d) && Math.abs(d) < 1e15 ? Long.toString((long) d) : v.toString();
        }
        return v instanceof Number ? readable(v) : null;
    }

    // an app label that throws when read is left out, and the metric is sent without it
    private static String readable(Object v) {
        try {
            return v.toString();
        } catch (Throwable e) {
            return null;
        }
    }

    /** The call as it came, with the size of each piece, so that two different ones never give the same text. */
    private static String shortcut(String name, Map<String, ?> labels) {
        if (labels.isEmpty()) return name;
        StringBuilder key = new StringBuilder(96).append(name);
        for (Map.Entry<String, ?> e : labels.entrySet()) {
            String value = labelText(e.getValue());
            if (e.getKey() == null || value == null) continue;
            key.append('\0').append(e.getKey().length()).append('=').append(e.getKey())
                    .append(value.length()).append(':').append(value);
        }
        return key.toString();
    }

    // ----- what turns on -----

    private static Mode modeOf(Object value) {
        switch (String.valueOf(value).trim().toLowerCase(Locale.ROOT)) {
            case "all":
            case "true":
                return Mode.ALL;
            case "off":
            case "false":
                return Mode.OFF;
            case "app":
                return Mode.APP;
            default:
                return null;
        }
    }

    /** What is on: {@code FITA_METRICS} wins over the option, and the public key does not send metrics. */
    static Mode mode(Object option, String fromEnv, boolean publicKey, Consumer<String> warn) {
        if (publicKey) return Mode.OFF;
        for (Object value : new Object[] {fromEnv, option}) {
            if (value == null || "".equals(value)) continue;
            Mode mode = modeOf(value);
            if (mode != null) return mode;
            warn.accept("metrics \"" + value + "\" does not exist: use all, app (only those from Fita.metric) or off.");
        }
        return Mode.ALL;
    }

    // ----- requests -----

    /** The labels of {@code http.server.request.duration}: the route is the template; without it, the URL is not sent. */
    static Map<String, String> requestLabels(String method, String route, Integer status) {
        Map<String, String> labels = new LinkedHashMap<>();
        String verb = method == null ? "" : method.toUpperCase(Locale.ROOT);
        labels.put("http.request.method", METHODS.contains(verb) ? verb : "_OTHER");
        if (route != null && !route.isEmpty()) labels.put("http.route", route);
        if (status != null) labels.put("http.response.status_code", status.toString());
        return labels;
    }
}
