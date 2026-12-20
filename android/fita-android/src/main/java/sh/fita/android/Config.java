package sh.fita.android;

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
    /** The cap on what waits on the device, in bytes, for the three queues together. */
    final long bufferBytes;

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
        String level = first(o.logLevel, "production".equals(env) ? "info" : "debug");
        Integer min = Logs.LEVELS.get(level.toLowerCase(Locale.ROOT));
        minLevel = min != null ? min : Logs.LEVELS.get("info");
        policy = o.redact != null ? o.redact.policy() : Redact.Policy.defaults();
        if (!policy.refused.isEmpty()) {
            StringBuilder names = new StringBuilder();
            for (String n : policy.refused) names.append(names.length() > 0 ? ", " : "").append(n);
            guard.warn("init:allow", "redact.allow does not release " + names
                    + ": passwords, tokens, keys, authorization and cookies never leave the app.");
        }
        service = first(o.service, device.packageName(), "android");
        release = first(o.release, device.appVersion());
        beforeSend = o.beforeSend;
        hybrid = o.hybrid;
        consented = !o.hybrid && !"pending".equals(o.consent);
        bufferBytes = o.bufferBytes > 0 ? Math.min(o.bufferBytes, MAX_BUFFER) : DEFAULT_BUFFER;
    }

    /** The first one that says something, trimmed; {@code null} if none does. */
    private static String first(String... values) {
        for (String v : values) if (v != null && !v.trim().isEmpty()) return v.trim();
        return null;
    }
}
