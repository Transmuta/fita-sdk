package sh.fita.android;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Map;
import java.util.regex.Pattern;

/**
 * The configuration for {@link Fita#init(android.content.Context, FitaOptions)}. Only the key is required.
 *
 * <pre>{@code
 * Fita.init(this, new FitaOptions().key("fita_br_pub_…").consent("pending"));
 * }</pre>
 *
 * <p>In Kotlin: {@code Fita.init(this, FitaOptions().key("fita_br_pub_…").consent("pending"))}.
 */
public final class FitaOptions {
    /** Sees each item before the queue and returns it changed, or {@code null} not to send it. */
    public interface BeforeSend {
        /**
         * Receives {@code {"type": "log" | "error" | "event" | "span", "data": {...}}}. Redaction runs afterwards,
         * always: not even what comes back from here takes a password out of the app.
         */
        Map<String, Object> apply(Map<String, Object> item);
    }

    String key;
    String host;
    String env;
    String release;
    String service;
    String logLevel;
    String consent;
    boolean captureUncaught = true;
    boolean anr = true;
    boolean screens = true;
    boolean traces = true;
    RedactOptions redact;
    BeforeSend beforeSend;
    Boolean enabled;
    Long bufferBytes;
    BatchOptions batch;
    Integer burstMax;
    Long burstPeriodMs;
    final List<Object> ignoreErrors = new ArrayList<>();
    final List<String> keepProperties = new ArrayList<>();
    // set by FitaBridge: only crashes and ANRs, without Analytics, flags or screens
    boolean hybrid;

    /** An empty configuration. */
    public FitaOptions() {}

    /** The project's <b>public</b> key ({@code fita_br_pub_…}). The secret one is rejected. */
    public FitaOptions key(String key) {
        this.key = key;
        return this;
    }

    /** Another ingest host (a proxy of the app's own). HTTPS only; HTTP only for localhost. */
    public FitaOptions host(String host) {
        this.host = host;
        return this;
    }

    /** The environment. Default: {@code production}. In {@code development}, nothing is sent. */
    public FitaOptions env(String env) {
        this.env = env;
        return this;
    }

    /** The app version. Default: the {@code versionName}. */
    public FitaOptions release(String release) {
        this.release = release;
        return this;
    }

    /** The app's name in logs and errors. Default: the package name. */
    public FitaOptions service(String service) {
        this.service = service;
        return this;
    }

    /** The minimum log level: {@code debug}, {@code info}, {@code warn} or {@code error}. */
    public FitaOptions logLevel(String logLevel) {
        this.logLevel = logLevel;
        return this;
    }

    /**
     * {@code pending} holds Analytics, and saves nothing that identifies the device, until
     * {@link Fita#consent(boolean) Fita.consent(true)}. Errors and logs always leave. Default: {@code granted}.
     */
    public FitaOptions consent(String consent) {
        this.consent = consent;
        return this;
    }

    /** Whether an error nobody handled goes to Fita. Default: yes. */
    public FitaOptions captureUncaught(boolean on) {
        this.captureUncaught = on;
        return this;
    }

    /** Whether the main thread blocked for 5 s becomes an error (ANR). Default: yes. */
    public FitaOptions anr(boolean on) {
        this.anr = on;
        return this;
    }

    /** Whether each {@code Activity} that appears becomes a screen view. Default: yes. */
    public FitaOptions screens(boolean on) {
        this.screens = on;
        return this;
    }

    /**
     * {@code false} keeps the device's traces (the app's start, the screens and the requests) off in this app. Without it,
     * they are turned on, and how many of them go is chosen, in Fita, where they are off by default. The
     * {@code traceparent} goes to the targets either way.
     */
    public FitaOptions traces(boolean on) {
        this.traces = on;
        return this;
    }

    /** What else to hide, and what to release from what is hidden by default. */
    public FitaOptions redact(RedactOptions redact) {
        this.redact = redact;
        return this;
    }

    /** Sees each item before the queue. Redaction runs afterwards, always. */
    public FitaOptions beforeSend(BeforeSend beforeSend) {
        this.beforeSend = beforeSend;
        return this;
    }

    /** {@code false} turns the SDK off without removing the calls from the code. */
    public FitaOptions enabled(boolean enabled) {
        this.enabled = enabled;
        return this;
    }

    /** The cap on what waits on the device while offline, in bytes. Default: 5 MB. */
    public FitaOptions bufferBytes(long bytes) {
        this.bufferBytes = bytes;
        return this;
    }

    /** When what is collected leaves: the interval, the items and the bytes. Default: 1 s, 100 items or 60 KB. */
    public FitaOptions batch(BatchOptions batch) {
        this.batch = batch;
        return this;
    }

    /**
     * The burst cap on logs: at most {@code max} logs within {@code periodMillis}; the ones over it are dropped, and a
     * log of the SDK says how many. {@code warn} and {@code error} count apart. Default: 10,000 per 5 s.
     */
    public FitaOptions burst(int max, long periodMillis) {
        this.burstMax = max;
        this.burstPeriodMs = periodMillis;
        return this;
    }

    /** {@code false} turns off the burst cap on logs. */
    public FitaOptions burst(boolean on) {
        this.burstMax = on ? null : 0;
        this.burstPeriodMs = null;
        return this;
    }

    /**
     * Errors that never go to Fita, by a piece of the message or of {@code Type: message}
     * ({@code "SocketTimeoutException"}), letter case included. Only the error itself is compared, not its causes. With
     * R8, the type of an error of the app has another name: prefer the message.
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
     * The user's properties Fita keeps and shows on the person's page. The others only decide flags. Default: none.
     */
    public FitaOptions keepProperties(String... names) {
        if (names != null) keepProperties.addAll(Arrays.asList(names));
        return this;
    }
}
