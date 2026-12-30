package sh.fita.android;

import java.util.ArrayList;
import java.util.List;
import java.util.Locale;

/**
 * The configuration, already decided: what came from {@link FitaOptions}, from the app and from the defaults,
 * in that order. After {@code init}, nobody reads the options anymore, and nothing here changes.
 */
final class Config {
    private static final long DEFAULT_BUFFER = 5L * 1024 * 1024;
    // no device has this much: it is only so that the math does not overflow for whoever asks for a huge cap
    private static final long MAX_BUFFER = 1L << 50;

    final Keys.Key key;
    final String host;
    final String service;
    final String env;
    final String release; // null: nobody said
    final int minLevel;
    /** In {@code development}, what would be sent is written to Logcat, and nothing is sent. */
    final boolean dryRun;
    /**
     * {@link FitaBridge} mode: Analytics, the visit, flags and the device id belong to the outer SDK (the Dart
     * one, the JavaScript one), and only the crash and the ANR leave from here.
     */
    final boolean hybrid;
    /** Does Analytics start allowed? */
    final boolean consented;
    final FitaOptions.BeforeSend beforeSend;
    final Redact.Policy policy;
    /** The cap on what waits on the device, in bytes, for the queues of logs, errors and events together. */
    final long bufferBytes;
    /** When what is collected leaves. */
    final BatchOptions.Batch batch;
    /** The burst cap on logs; 0 turns it off. */
    final int burstMax;
    final long burstPeriodMs;
    /** The errors the app does not want in Fita. */
    final IgnoredErrors ignored;
    /** May the device's traces go, if Fita wants them? */
    final boolean traces;
    /** The user's properties Fita keeps; the others only decide flags. */
    final List<String> keepProperties;

    /**
     * The configuration, or {@code null} if the SDK should not turn on: it was disabled, or the key or the host
     * is no good (with a warning saying why).
     */
    static Config read(FitaOptions o, Device device, Guard guard) {
        if (Boolean.FALSE.equals(o.enabled)) return null;
        Keys.Key key = Keys.parseKey(o.key);
        if (!key.ok()) {
            guard.warn("init:key", key.error + ": the SDK stays off. Use the project's public key (fita_br_pub_…).");
            return null;
        }
        if ("secret".equals(key.kind)) {
            guard.print(Guard.ERROR, "the SECRET key is in the app's code, in plain sight of anyone who opens the APK: the SDK stays off. "
                    + "Replace it with the public key (fita_br_pub_…) and rotate the secret one in the project's settings.");
            return null;
        }
        String host = o.host != null ? Keys.safeHost(o.host) : Keys.regionHost(key.region);
        if (host == null) {
            guard.warn("init:host", "the host must be HTTPS (HTTP only for localhost): the key cannot cross the network "
                    + "unencrypted. The SDK stays off.");
            return null;
        }
        return new Config(o, key, host, device, guard);
    }

    private Config(FitaOptions o, Keys.Key key, String host, Device device, Guard guard) {
        this.key = key;
        this.host = host;
        env = first(o.env, "production");
        dryRun = "development".equals(env);
        String byDefault = "production".equals(env) ? "info" : "debug";
        String level = first(o.logLevel, byDefault);
        Integer min = Logs.LEVELS.get(level.toLowerCase(Locale.ROOT));
        if (min == null) {
            guard.warn("init:logLevel", "the log level " + level + " does not exist (debug, info, warn or error): using " + byDefault + ".");
        }
        minLevel = min != null ? min : Logs.LEVELS.get(byDefault);
        policy = o.redact != null ? o.redact.policy() : Redact.Policy.defaults();
        if (!policy.released.isEmpty()) {
            guard.warn("init:allow", "redact.allow lets " + list(policy.released) + " through: the value goes to Fita in the clear.");
        }
        service = first(o.service, device.packageName(), "android");
        release = first(o.release, device.appVersion());
        if (release == null && !dryRun) {
            guard.warn("init:release", "no release: give the app a versionName, or set release in FitaOptions, so Fita can tell "
                    + "which version an error started in.");
        }
        beforeSend = o.beforeSend;
        hybrid = o.hybrid;
        String consent = first(o.consent, "granted");
        if (!"pending".equalsIgnoreCase(consent) && !"granted".equalsIgnoreCase(consent)) {
            guard.warn("init:consent", "consent " + consent + " does not exist (granted or pending): using granted.");
        }
        consented = !o.hybrid && !"pending".equalsIgnoreCase(consent);
        if (o.bufferBytes != null && o.bufferBytes <= 0) {
            guard.warn("init:bufferBytes", "bufferBytes must be above 0: using " + DEFAULT_BUFFER + ".");
        }
        bufferBytes = o.bufferBytes != null && o.bufferBytes > 0 ? Math.min(o.bufferBytes, MAX_BUFFER) : DEFAULT_BUFFER;
        batch = new BatchOptions.Batch(o.batch, guard);
        boolean burstOk = (o.burstMax == null || o.burstMax >= 0) && (o.burstPeriodMs == null || o.burstPeriodMs > 0);
        if (!burstOk) {
            guard.warn("init:burst", "burst needs a maximum from 0 up and a period from 1 ms up: using " + Burst.MAX + " logs per "
                    + Burst.PERIOD_MS + " ms.");
        }
        burstMax = burstOk && o.burstMax != null ? o.burstMax : Burst.MAX;
        burstPeriodMs = burstOk && o.burstPeriodMs != null ? o.burstPeriodMs : Burst.PERIOD_MS;
        ignored = new IgnoredErrors(o.ignoreErrors, guard);
        traces = o.traces && !o.hybrid;
        keepProperties = new ArrayList<>();
        for (String name : o.keepProperties) if (name != null && !name.trim().isEmpty()) keepProperties.add(name.trim());
    }

    private static String list(List<String> names) {
        StringBuilder out = new StringBuilder();
        for (String n : names) out.append(out.length() > 0 ? ", " : "").append(n);
        return out.toString();
    }

    /** The first one that says something, trimmed; {@code null} if none does. */
    private static String first(String... values) {
        for (String v : values) if (v != null && !v.trim().isEmpty()) return v.trim();
        return null;
    }
}
