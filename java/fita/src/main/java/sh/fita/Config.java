package sh.fita;

import java.net.InetAddress;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.function.Function;
import java.util.function.UnaryOperator;
import java.util.regex.Pattern;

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
    private static final Duration MIN_FLAGS = Duration.ofSeconds(1);
    private static final Duration MAX_FLAGS = Duration.ofHours(1);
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
    /** The burst cap on logs; 0 turns it off. */
    final int burstMax;
    final long burstPeriodMs;
    /** The errors never sent. */
    final IgnoredErrors ignored;
    /** The request's last steps go with its error. */
    final boolean breadcrumbs;
    /** The steps and the spans keep the whole path of an address. */
    final boolean fullPaths;
    /** The user's properties Fita keeps; the others only decide flags. */
    final List<String> keepProperties;
    /** The requests that become neither a trace nor a request metric. */
    final Routine routine;
    /** Where the {@code traceparent} goes in outgoing calls: texts, in lower case, and expressions. */
    final List<Object> targets;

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

        /** The variable as yes or no; anything else, and the code decides. */
        boolean choice(String name, boolean code) {
            String v = get(name);
            Boolean said = v == null ? null : Config.choice(v);
            return said == null ? code : said;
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
        boolean production = "production".equals(env);
        String level = first(vars.get("FITA_LOG_LEVEL"), o.logLevel, production ? "info" : "debug");
        Integer min = Logs.LEVELS.get(level.toLowerCase(Locale.ROOT));
        if (min == null) {
            guard.warn("init:logLevel", "the log level " + level + " does not exist (debug, info, warn or error): using "
                    + (production ? "info" : "debug") + ".");
        }
        minLevel = min != null ? min : Logs.LEVELS.get(production ? "info" : "debug");
        policy = o.redact != null ? o.redact.policy() : Redact.Policy.defaults();
        if (!policy.released.isEmpty()) {
            guard.warn("init:allow", "redact.allow lets " + String.join(", ", policy.released)
                    + " through: the value goes to Fita in the clear.");
        }
        String named = first(vars.get("FITA_SERVICE"), o.service, vars.get("OTEL_SERVICE_NAME"));
        service = named != null ? named : first(MainJar.title(), "java");
        release = release(vars, o.release);
        beforeSend = o.beforeSend;
        if (release == null && !dryRun) {
            guard.warn("init:release", "no release: set FITA_RELEASE to this deploy's commit (or release in FitaOptions), so Fita can "
                    + "tell which deploy an error started in. In Kubernetes, which reports no commit, put it in the image at build "
                    + "time or in the pod's env from a label: https://fita.sh/docs/sdk#release");
        }
        flagsInterval = flagsInterval(o.flagsInterval, guard);
        serverName = hostname();
        serverless = vars.any(SERVERLESS);
        sampleRate = sampleRate(vars.get("FITA_SAMPLE_RATE"), o.sampleRate, guard);
        bufferBytes = o.bufferBytes > 0 ? o.bufferBytes : DEFAULT_BUFFER;
        batch = new Batch(o.batch, guard);
        metrics = Metrics.mode(o.metrics, vars.get("FITA_METRICS"), key.isPublic(), m -> guard.warn("init:metrics", m));
        boolean burstOk = (o.burstMax == null || o.burstMax >= 0)
                && (o.burstPeriod == null || o.burstPeriod.compareTo(Duration.ofMillis(1)) >= 0);
        if (!burstOk) {
            guard.warn("init:burst", "burst needs a maximum from 0 up and a period from 1 ms up: using " + Burst.MAX + " logs per "
                    + Burst.PERIOD_MS + " ms.");
        }
        burstMax = burstOk && o.burstMax != null ? o.burstMax : Burst.MAX;
        burstPeriodMs = burstOk && o.burstPeriod != null ? millis(o.burstPeriod) : Burst.PERIOD_MS;
        ignored = new IgnoredErrors(o.ignoreErrors, guard);
        breadcrumbs = o.breadcrumbs;
        fullPaths = o.breadcrumbsFullPaths;
        keepProperties = names(o.keepProperties);
        List<String> paths = new ArrayList<>(o.ignorePaths);
        paths.addAll(Routine.split(vars.get("FITA_IGNORE_PATHS")));
        routine = new Routine(Routine.paths(paths, vars.choice("FITA_TRACE_ROUTINE", o.traceRoutine)),
                vars.choice("FITA_IGNORE_STATIC_ASSETS", o.ignoreStaticAssets));
        String fromEnv = vars.get("FITA_TRACE_PROPAGATION_TARGETS");
        targets = targets(fromEnv != null ? Routine.split(fromEnv) : o.tracePropagationTargets, guard);
    }

    private static long millis(Duration d) {
        try {
            return d.toMillis();
        } catch (ArithmeticException e) {
            return Long.MAX_VALUE / 2;
        }
    }

    private static List<String> names(List<String> given) {
        List<String> out = new ArrayList<>();
        for (String name : given) if (name != null && !name.trim().isEmpty()) out.add(name.trim());
        return out;
    }

    /** The hosts and the beginnings of a URL in lower case; what is neither a text nor an expression is left out. */
    static List<Object> targets(List<?> given, Guard guard) {
        List<Object> out = new ArrayList<>();
        for (Object target : given) {
            if (target instanceof Pattern) {
                out.add(target);
            } else if (target instanceof String) {
                String t = ((String) target).trim().toLowerCase(Locale.ROOT);
                if (!t.isEmpty()) out.add(t);
            } else {
                guard.warn("init:tracePropagationTargets", "tracePropagationTargets takes hosts, *.domain, beginnings of a URL and "
                        + "expressions: what is not one was left out.");
            }
        }
        return out;
    }

    // from 1 s to 1 h: each check is a request to Fita
    private static double flagsInterval(Duration asked, Guard guard) {
        if (asked == null) return 30.0;
        Duration kept = asked.compareTo(MIN_FLAGS) < 0 ? MIN_FLAGS : asked.compareTo(MAX_FLAGS) > 0 ? MAX_FLAGS : asked;
        if (!kept.equals(asked)) {
            guard.warn("init:flagsInterval", "flagsInterval goes from 1 s to 1 h: using " + kept.toSeconds() + " s.");
        }
        return kept.toMillis() / 1000.0;
    }

    /** Yes or no, in the words of an environment variable; {@code null} for anything else. */
    static Boolean choice(String value) {
        switch (value.trim().toLowerCase(Locale.ROOT)) {
            case "true": case "1": case "on": case "yes":
                return true;
            case "false": case "0": case "off": case "no":
                return false;
            default:
                return null;
        }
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
            double seconds = o == null || o.interval == null ? 1.0 : o.interval.toNanos() / 1e9;
            interval = Math.min(60.0, Math.max(0.1, seconds));
            if (interval != seconds) clamped(guard, "the interval goes from 0.1 s to 60 s");
            int askedItems = o == null || o.maxItems == null ? MAX_ITEMS : o.maxItems;
            items = Math.min(MAX_ITEMS, Math.max(1, askedItems));
            if (items != askedItems) clamped(guard, "the maximum items go from 1 to 500");
            long askedBytes = o == null || o.maxBytes == null ? MAX_BYTES : o.maxBytes;
            bytes = (int) Math.min(MAX_BYTES, Math.max(1024, askedBytes));
            if (bytes != askedBytes) clamped(guard, "the maximum bytes go from 1 KB to 1 MB");
        }

        private static void clamped(Guard guard, String limit) {
            guard.warn("init:batch:" + limit, "batch went past the limit, and stays at it: " + limit + ".");
        }
    }
}
