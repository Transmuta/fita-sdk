package sh.fita;

import java.net.InetAddress;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.function.Function;
import java.util.function.UnaryOperator;

/**
 * The configuration, already decided: what came from the environment, from {@link FitaOptions} and from the
 * defaults, in that order. After {@code init}, nobody reads the environment or the options again, and nothing
 * here changes.
 */
final class Config {
    // the app's commit, in each provider's variable
    private static final String[] RELEASE_VARS = {
        "RENDER_GIT_COMMIT", "RAILWAY_GIT_COMMIT_SHA", "HEROKU_SLUG_COMMIT", "SOURCE_VERSION",
        "VERCEL_GIT_COMMIT_SHA", "GITHUB_SHA", "CI_COMMIT_SHA", "K_REVISION",
    };

    // where the process is a function that freezes between calls, and each instance has its own machine name
    private static final String[] SERVERLESS = {
        "AWS_LAMBDA_FUNCTION_NAME", "VERCEL", "K_SERVICE", "FUNCTIONS_WORKER_RUNTIME", "NETLIFY",
    };

    private static final List<String> REGIONS = Arrays.asList("br", "us", "de");
    private static final long DEFAULT_BUFFER = 10L * 1024 * 1024;

    final Keys.Key key;
    final String host;
    final String service;
    final String env;
    final String release; // null = nobody said
    final int minLevel;
    /** In {@code development}, what would be sent is written to the console, and nothing is sent. */
    final boolean dryRun;
    final UnaryOperator<Map<String, Object>> beforeSend;
    final Redact.Policy policy;
    /** How often the flag rules are checked, in seconds. */
    final double flagsInterval;
    final String serverName;
    final boolean serverless;
    /** The trace sample rate; {@code NaN} when nobody said, and then the tracing package's applies. */
    final double sampleRate;
    final long bufferBytes;
    final Batch batch;
    final Metrics.Mode metrics;

    /** Reads the environment variables: the trimmed text, or {@code null} if empty. */
    private static final class Env {
        private final Function<String, String> source;

        Env(Function<String, String> source) {
            this.source = source;
        }

        String get(String name) {
            try {
                return first(source.apply(name));
            } catch (Throwable e) {
                return null; // the app does not allow reading it
            }
        }

        boolean any(String[] names) {
            for (String name : names) if (get(name) != null) return true;
            return false;
        }
    }

    /**
     * The configuration, or {@code null} if the SDK should not turn on: it was turned off, or the key or the
     * host is no good (with a warning saying why).
     */
    static Config read(FitaOptions o, Function<String, String> environment, Guard guard) {
        Env env = new Env(environment);
        if (Boolean.FALSE.equals(o.enabled) || "false".equalsIgnoreCase(env.get("FITA_ENABLED"))) return null;
        Keys.Key key = Keys.parseKey(first(env.get("FITA_KEY"), o.key));
        if (!key.ok()) {
            guard.warn("init:key", key.error + ": the SDK stays off. Set FITA_KEY to the project's secret key.");
            return null;
        }
        if (key.isPublic()) {
            guard.warn("init:public", "on a server, use the secret key (fita_…_sec_…): the public one only sends events "
                    + "and reads flags, and logs and errors will be rejected.");
        }
        checkRegion(first(env.get("FITA_REGION"), o.region), key.region, guard);
        String rawHost = first(env.get("FITA_HOST"), o.host);
        String host = rawHost != null ? Keys.safeHost(rawHost) : Keys.regionHost(key.region);
        if (host == null) {
            guard.warn("init:host", "the host must be HTTPS (HTTP only for localhost): the key cannot cross the network "
                    + "unencrypted. The SDK stays off.");
            return null;
        }
        return new Config(o, env, key, host, guard);
    }

    private Config(FitaOptions o, Env vars, Keys.Key key, String host, Guard guard) {
        this.key = key;
        this.host = host;
        env = first(vars.get("FITA_ENV"), o.env, "production");
        dryRun = "development".equals(env);
        String level = first(vars.get("FITA_LOG_LEVEL"), o.logLevel, "production".equals(env) ? "info" : "debug");
        Integer min = Logs.LEVELS.get(level.toLowerCase(Locale.ROOT));
        minLevel = min != null ? min : Logs.LEVELS.get("info");
        policy = o.redact != null ? o.redact.policy() : Redact.Policy.defaults();
        if (!policy.refused.isEmpty()) {
            guard.warn("init:allow", "redact.allow does not release " + String.join(", ", policy.refused)
                    + ": passwords, tokens, keys, authorization and cookies never leave the app.");
        }
        String named = first(vars.get("FITA_SERVICE"), o.service, vars.get("OTEL_SERVICE_NAME"));
        service = named != null ? named : first(MainJar.title(), "java");
        release = release(vars, o.release);
        beforeSend = o.beforeSend;
        flagsInterval = o.flagsInterval != null && !o.flagsInterval.isNegative() && !o.flagsInterval.isZero()
                ? o.flagsInterval.toMillis() / 1000.0 : 30.0;
        serverName = hostname();
        serverless = vars.any(SERVERLESS);
        sampleRate = sampleRate(vars.get("FITA_SAMPLE_RATE"), o.sampleRate, guard);
        bufferBytes = o.bufferBytes > 0 ? o.bufferBytes : DEFAULT_BUFFER;
        batch = new Batch(o.batch, guard);
        metrics = Metrics.mode(o.metrics, vars.get("FITA_METRICS"), key.isPublic(), m -> guard.warn("init:metrics", m));
    }

    /** The first one that says something, trimmed; {@code null} if none does. */
    private static String first(String... values) {
        for (String v : values) if (v != null && !v.trim().isEmpty()) return v.trim();
        return null;
    }

    // the key already says the region: a different one in the configuration is only a warning
    private static void checkRegion(String asked, String region, Guard guard) {
        if (asked == null) return;
        String wanted = asked.toLowerCase(Locale.ROOT);
        if (!REGIONS.contains(wanted)) {
            guard.warn("init:region", "the region " + wanted + " does not exist (br, us or de); the key's applies, " + region + ".");
        } else if (!wanted.equals(region)) {
            guard.warn("init:region", "the key is from the region " + region + ", and data does not change regions: "
                    + "the key's applies, not " + wanted + ".");
        }
    }

    private static String release(Env env, String option) {
        String release = first(env.get("FITA_RELEASE"), option);
        for (int i = 0; release == null && i < RELEASE_VARS.length; i++) release = env.get(RELEASE_VARS[i]);
        return release;
    }

    // FITA_SAMPLE_RATE wins over init; outside [0, 1] it becomes the limit. NaN = nobody said.
    private static double sampleRate(String fromEnv, Double option, Guard guard) {
        double r = Double.NaN;
        if (fromEnv != null) {
            try {
                r = Double.parseDouble(fromEnv);
            } catch (NumberFormatException e) {
                guard.warn("init:sample", "FITA_SAMPLE_RATE is not a number (" + fromEnv + "), and was ignored.");
            }
        }
        if (Double.isNaN(r) && option != null) r = option;
        if (Double.isNaN(r) || (r >= 0 && r <= 1)) return r;
        double limit = r > 1 ? 1.0 : 0.0;
        guard.warn("init:sample", "sampleRate goes from 0 to 1; " + r + " became " + (int) limit + ".");
        return limit;
    }

    private static String hostname() {
        try {
            return InetAddress.getLocalHost().getHostName();
        } catch (Throwable e) {
            return "";
        }
    }

    /** The send batch: the interval (in seconds), the maximum items and bytes, with the default as the cap. */
    static final class Batch {
        private static final int MAX_ITEMS = 500;
        private static final int MAX_BYTES = 1024 * 1024;

        final double interval;
        final int items;
        final int bytes;

        private Batch(BatchOptions o, Guard guard) {
            List<String> clamped = new ArrayList<>();
            double seconds = o == null || o.interval == null ? 1.0 : o.interval.toNanos() / 1e9;
            interval = Math.min(60.0, Math.max(0.1, seconds));
            if (interval != seconds) clamped.add("the interval goes from 0.1 s to 60 s");
            int askedItems = o == null || o.maxItems == null ? MAX_ITEMS : o.maxItems;
            items = Math.min(MAX_ITEMS, Math.max(1, askedItems));
            if (items != askedItems) clamped.add("the maximum items go from 1 to 500");
            long askedBytes = o == null || o.maxBytes == null ? MAX_BYTES : o.maxBytes;
            bytes = (int) Math.min(MAX_BYTES, Math.max(1024, askedBytes));
            if (bytes != askedBytes) clamped.add("the maximum bytes go from 1 KB to 1 MB");
            if (!clamped.isEmpty()) {
                guard.warn("init:batch", "batch went past the limit, and stays at it: " + String.join("; ", clamped) + ".");
            }
        }
    }
}
