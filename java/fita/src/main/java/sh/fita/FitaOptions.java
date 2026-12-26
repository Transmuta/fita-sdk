package sh.fita;

import java.time.Duration;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Map;
import java.util.function.UnaryOperator;
import java.util.regex.Pattern;

/**
 * The configuration for {@link Fita#init(FitaOptions)}. Everything is optional, and the environment variables
 * ({@code FITA_KEY}, {@code FITA_HOST}, {@code FITA_REGION}, {@code FITA_SERVICE}, {@code FITA_ENV},
 * {@code FITA_RELEASE}, {@code FITA_LOG_LEVEL}, {@code FITA_SAMPLE_RATE}, {@code FITA_METRICS},
 * {@code FITA_TRACE_ROUTINE}, {@code FITA_IGNORE_STATIC_ASSETS}, {@code FITA_TRACE_PROPAGATION_TARGETS},
 * {@code FITA_ENABLED}) win over the code; the paths of {@code FITA_IGNORE_PATHS} add to it.
 *
 * <pre>{@code
 * Fita.init(new FitaOptions().service("checkout").redact(new RedactOptions().allow("card_brand")));
 * }</pre>
 */
public final class FitaOptions {
    // transient: whoever dumps the options by their fields (Gson, a ToStringBuilder) does not get the key
    transient String key;
    String service;
    String env;
    String release;
    String host;
    String region;
    String logLevel;
    Double sampleRate;
    Object metrics;
    BatchOptions batch;
    boolean julBridge = true;
    boolean captureUncaught = true;
    boolean flushOnExit = true;
    RedactOptions redact;
    UnaryOperator<Map<String, Object>> beforeSend;
    Boolean enabled;
    long bufferBytes;
    Duration flagsInterval;
    Integer burstMax;
    Duration burstPeriod;
    boolean breadcrumbs = true;
    boolean breadcrumbsFullPaths;
    boolean traceRoutine;
    boolean ignoreStaticAssets = true;
    // texts and expressions, as the app gave them
    final List<Object> ignoreErrors = new ArrayList<>();
    final List<Object> tracePropagationTargets = new ArrayList<>();
    final List<String> keepProperties = new ArrayList<>();
    final List<String> ignorePaths = new ArrayList<>();

    /** An empty configuration: everything comes from the environment or from the defaults. */
    public FitaOptions() {}

    /** The project's secret key ({@code fita_br_sec_…}). Better left in {@code FITA_KEY}. */
    public FitaOptions key(String key) {
        this.key = key;
        return this;
    }

    /**
     * The service name, shown on every log, error and trace. Without it, {@code OTEL_SERVICE_NAME}, then the
     * {@code Implementation-Title} in the manifest of the app's jar and, at last, {@code java}.
     */
    public FitaOptions service(String service) {
        this.service = service;
        return this;
    }

    /** The environment. Default: {@code production}. In {@code development}, nothing is sent. */
    public FitaOptions env(String env) {
        this.env = env;
        return this;
    }

    /** The app's version (the commit). Without it, the one in the variables of the most common providers. */
    public FitaOptions release(String release) {
        this.release = release;
        return this;
    }

    /** The ingest host. HTTPS only; HTTP only on the machine itself. Default: the one for the key's region. */
    public FitaOptions host(String host) {
        this.host = host;
        return this;
    }

    /**
     * The region ({@code br}, {@code us} or {@code de}), which without {@code host} becomes
     * {@code https://in-<region>.fita.sh}. The key already says the region; if this one differs, the key's
     * applies (data does not change regions), and the SDK warns.
     */
    public FitaOptions region(String region) {
        this.region = region;
        return this;
    }

    /**
     * The fraction of requests that become a trace ({@code 0.1} = 10%), with {@code sh.fita:fita-tracing}.
     * A request with an error always becomes a whole trace. {@code FITA_SAMPLE_RATE} wins; this one wins over
     * the one in {@code FitaTracing.start}. Default: 1.
     */
    public FitaOptions sampleRate(double sampleRate) {
        this.sampleRate = sampleRate;
        return this;
    }

    /**
     * Metrics: {@code all} (the default) sends those from {@code Fita.metric}, those of the process (memory,
     * CPU, threads, GC) and, with an integration, the request duration; {@code app}, only those from
     * {@code Fita.metric}; {@code off}, none. {@code FITA_METRICS} wins over this. One point per series is
     * sent every minute, and they count towards the plan's GB.
     */
    public FitaOptions metrics(String mode) {
        this.metrics = mode;
        return this;
    }

    /** Metrics: {@code true} is {@code all}, and {@code false} is {@code off}. */
    public FitaOptions metrics(boolean on) {
        this.metrics = on;
        return this;
    }

    /** The send batch: the interval, the maximum items and bytes. Default: 1 s, 500 items or 1 MB. */
    public FitaOptions batch(BatchOptions batch) {
        this.batch = batch;
        return this;
    }

    /**
     * The minimum log level: {@code debug}, {@code info}, {@code warn} or {@code error}. Default:
     * {@code info} in {@code production} and {@code debug} elsewhere.
     */
    public FitaOptions logLevel(String logLevel) {
        this.logLevel = logLevel;
        return this;
    }

    /** Whether what the app writes through {@code java.util.logging} also goes to Fita. Default: yes. */
    public FitaOptions julBridge(boolean on) {
        this.julBridge = on;
        return this;
    }

    /** Whether an error nobody handled goes to Fita. Default: yes. */
    public FitaOptions captureUncaught(boolean on) {
        this.captureUncaught = on;
        return this;
    }

    /** Whether the end of the process waits up to 2 s for the requests. Default: yes. */
    public FitaOptions flushOnExit(boolean on) {
        this.flushOnExit = on;
        return this;
    }

    /** What else to hide, and what to release from those hidden by default. */
    public FitaOptions redact(RedactOptions redact) {
        this.redact = redact;
        return this;
    }

    /**
     * Sees each item before the queue ({@code {"type": ..., "data": {...}}}) and returns the item, changed or
     * not, or {@code null} not to send it. Redaction runs afterwards, always.
     */
    public FitaOptions beforeSend(UnaryOperator<Map<String, Object>> beforeSend) {
        this.beforeSend = beforeSend;
        return this;
    }

    /** {@code false} turns the SDK off (like {@code FITA_ENABLED=false}). */
    public FitaOptions enabled(boolean enabled) {
        this.enabled = enabled;
        return this;
    }

    /** The cap of the queue, in bytes. Default: 10 MB. */
    public FitaOptions bufferBytes(long bytes) {
        this.bufferBytes = bytes;
        return this;
    }

    /** How often the flag rules are checked, from 1 s to 1 h. Default: 30 s. */
    public FitaOptions flagsInterval(Duration interval) {
        this.flagsInterval = interval;
        return this;
    }

    /**
     * The burst cap on logs: at most {@code max} logs within {@code period}; the ones over it are dropped, and a log
     * of the SDK says how many. {@code warn} and {@code error} count apart. Default: 10,000 per 5 s.
     */
    public FitaOptions burst(int max, Duration period) {
        this.burstMax = max;
        this.burstPeriod = period;
        return this;
    }

    /** {@code false} turns off the burst cap on logs. */
    public FitaOptions burst(boolean on) {
        this.burstMax = on ? null : (Integer) 0;
        this.burstPeriod = null;
        return this;
    }

    /**
     * Errors that never go to Fita, by a piece of the message or of {@code Type: message}
     * ({@code "ClientAbortException"}), letter case included. Only the error itself is compared, not its causes.
     */
    public FitaOptions ignoreErrors(String... texts) {
        if (texts != null) ignoreErrors.addAll(Arrays.asList(texts));
        return this;
    }

    /** Errors that never go to Fita, by an expression over the message or over {@code Type: message}. */
    public FitaOptions ignoreErrors(Pattern... expressions) {
        if (expressions != null) ignoreErrors.addAll(Arrays.asList(expressions));
        return this;
    }

    /**
     * Whether the last steps of a request (its logs and the calls it made) go with its error. Default: yes, without
     * the query of each address and what in the path can be a secret.
     */
    public FitaOptions breadcrumbs(boolean on) {
        this.breadcrumbs = on;
        return this;
    }

    /** {@code true} keeps the whole path of each address, in the steps and in the spans. Default: no. */
    public FitaOptions breadcrumbsFullPaths(boolean on) {
        this.breadcrumbsFullPaths = on;
        return this;
    }

    /**
     * The user's properties Fita keeps and shows on the person's page. The others only decide flags. Default: none.
     */
    public FitaOptions keepProperties(String... names) {
        if (names != null) keepProperties.addAll(Arrays.asList(names));
        return this;
    }

    /**
     * More paths whose requests become neither a trace nor a request metric, besides {@code /health}, {@code /healthz},
     * {@code /ready}, {@code /readyz}, {@code /livez} and {@code /metrics}, with what is under each one.
     * {@code FITA_IGNORE_PATHS} (separated by commas) adds to them.
     */
    public FitaOptions ignorePaths(String... paths) {
        if (paths != null) ignorePaths.addAll(Arrays.asList(paths));
        return this;
    }

    /** {@code true} keeps the traces and the request metrics of the health probe and of the metrics scrape. */
    public FitaOptions traceRoutine(boolean on) {
        this.traceRoutine = on;
        return this;
    }

    /** {@code false} keeps the traces and the request metrics of the static files (scripts, styles, images). */
    public FitaOptions ignoreStaticAssets(boolean on) {
        this.ignoreStaticAssets = on;
        return this;
    }

    /**
     * The addresses that get the {@code traceparent} in the app's outgoing calls: an exact host
     * ({@code api.example.com}, with the port or not), its subdomains ({@code *.example.com}), the beginning of a URL
     * or {@code *}. Default: none, so the trace's id does not go to another company.
     */
    public FitaOptions tracePropagationTargets(String... targets) {
        if (targets != null) tracePropagationTargets.addAll(Arrays.asList(targets));
        return this;
    }

    /** The addresses that get the {@code traceparent}, by an expression over the whole URL. */
    public FitaOptions tracePropagationTargets(Pattern... expressions) {
        if (expressions != null) tracePropagationTargets.addAll(Arrays.asList(expressions));
        return this;
    }
}
