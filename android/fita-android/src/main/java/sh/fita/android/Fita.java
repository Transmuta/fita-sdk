package sh.fita.android;

import android.app.Application;
import android.content.Context;
import android.util.Log;
import java.util.Collections;
import java.util.Map;

/**
 * The Fita SDK for Android (https://fita.sh/docs/sdk): Analytics, errors, logs and Flags, with the
 * project's <b>public</b> key, in Java and in Kotlin.
 *
 * <pre>{@code
 * class ShopApp : Application() {
 *     override fun onCreate() {
 *         super.onCreate()
 *         Fita.init(this, "fita_br_pub_…")
 *     }
 * }
 *
 * Fita.identify(user.id, mapOf("email" to user.email))
 * if (Fita.flag("free-shipping", false)) showFreeShipping()
 * Fita.track("purchased", mapOf("revenue" to 129.9, "order" to 88231))
 * }</pre>
 *
 * <p>By itself, after {@code init}: each {@code Activity} that appears becomes a screen view, the app
 * launch (with the start-up time), the error nobody handled (sent right away, or on the next launch) and
 * the main thread blocked for 5 s (ANR). Offline, what the SDK sends waits on the device (up to 5 MB, for
 * up to 24 h).
 *
 * <p>No call here throws into the app, and none goes to the network on the caller's thread: sending
 * happens on a background thread. An internal error becomes a warning in Logcat (the {@code fita} tag),
 * once a minute per topic. Only the Android framework and the standard library: whoever installs it gets
 * no third-party code.
 */
public final class Fita {
    private Fita() {}

    /** The SDK version. */
    public static final String VERSION = Version.VALUE;

    private static final Object LOCK = new Object();
    private static volatile Client client;
    static volatile boolean early; // a call before init was already warned about

    /** Turns the SDK on with the project's public key. Call it in {@code Application.onCreate}. */
    public static void init(Context context, String key) {
        init(context, new FitaOptions().key(key));
    }

    /** Turns the SDK on. Call it in {@code Application.onCreate}, before the first screen opens. */
    public static void init(Context context, FitaOptions options) {
        try {
            synchronized (LOCK) {
                Client c = client;
                if (c == null) {
                    if (context == null) {
                        Log.w(AndroidPlatform.TAG, "Fita.init without the app's Context: the SDK stays off.");
                        return;
                    }
                    c = new Client(new AndroidPlatform(context), new Transport());
                    client = c;
                }
                FitaOptions o = options != null ? options : new FitaOptions();
                if (c.init(o)) {
                    Context app = context.getApplicationContext();
                    Hooks.install(app instanceof Application ? (Application) app : null, c, o);
                }
            }
        } catch (Throwable e) {
            try {
                Log.w(AndroidPlatform.TAG, "internal error in init, the app carries on: " + e);
            } catch (Throwable ignored) {
                // not even the warning takes the app down
            }
        }
    }

    /** A {@code debug} log. */
    public static void debug(String message) {
        log("debug", message, null);
    }

    /** A {@code debug} log, with fields. */
    public static void debug(String message, Map<String, ?> fields) {
        log("debug", message, fields);
    }

    /** A {@code debug} log, with an error in the {@code error} field: its type, message, stack and causes. */
    public static void debug(String message, Throwable error) {
        log("debug", message, error == null ? null : Collections.singletonMap("error", error));
    }

    /** An {@code info} log. */
    public static void info(String message) {
        log("info", message, null);
    }

    /** An {@code info} log, with fields. */
    public static void info(String message, Map<String, ?> fields) {
        log("info", message, fields);
    }

    /** An {@code info} log, with an error in the {@code error} field: its type, message, stack and causes. */
    public static void info(String message, Throwable error) {
        log("info", message, error == null ? null : Collections.singletonMap("error", error));
    }

    /** A {@code warn} log. */
    public static void warn(String message) {
        log("warn", message, null);
    }

    /** A {@code warn} log, with fields. */
    public static void warn(String message, Map<String, ?> fields) {
        log("warn", message, fields);
    }

    /** A {@code warn} log, with an error in the {@code error} field: its type, message, stack and causes. */
    public static void warn(String message, Throwable error) {
        log("warn", message, error == null ? null : Collections.singletonMap("error", error));
    }

    /** An {@code error} log. */
    public static void error(String message) {
        log("error", message, null);
    }

    /** An {@code error} log, with fields. */
    public static void error(String message, Map<String, ?> fields) {
        log("error", message, fields);
    }

    /** An {@code error} log, with an error in the {@code error} field: its type, message, stack and causes. */
    public static void error(String message, Throwable error) {
        log("error", message, error == null ? null : Collections.singletonMap("error", error));
    }

    private static void log(String level, String message, Map<String, ?> fields) {
        Client c = on(level);
        if (c != null) c.log(level, message, fields);
    }

    // The client, or null before init: said once, because the call that came too early leaves no other trace.
    private static Client on(String call) {
        Client c = client;
        if (c == null && !early) {
            early = true;
            try {
                Log.w(AndroidPlatform.TAG, "Fita." + call + " was called before Fita.init: until then, nothing is sent and flags "
                        + "answer the fallback. Call Fita.init in Application.onCreate.");
            } catch (Throwable e) {
                // not even the warning takes the app down
            }
        }
        return c;
    }

    /**
     * Sends an error, with the chain of causes and the stack. Returns the event id (the same one Fita shows),
     * or {@code null}. An error that was already sent is not sent again: the id is the earlier one.
     */
    public static String captureError(Throwable error) {
        return captureError(error, null);
    }

    /** Sends an error with fields. */
    public static String captureError(Throwable error, Map<String, ?> fields) {
        Client c = on("captureError");
        return c != null ? c.captureError(error, fields) : null;
    }

    /** Says who the user is. Call it on login and at app launch, when the user is already logged in. */
    public static void identify(String id) {
        identify(id, null);
    }

    /**
     * Says who the user is, with {@code email}, {@code company} and {@code properties} (a map of texts, numbers and
     * booleans, for the flag rules by property): the device's anonymous history becomes theirs, and the flags are
     * fetched again for them. Of the properties, only those in {@link FitaOptions#keepProperties} are kept in Fita.
     */
    public static void identify(String id, Map<String, ?> traits) {
        Client c = on("identify");
        if (c != null) c.identify(id, traits);
    }

    /** Says who the user is, by a number. */
    public static void identify(long id) {
        identify(String.valueOf(id), null);
    }

    /** Says who the user is, by a number, with {@code email}, {@code company} and {@code properties}. */
    public static void identify(long id, Map<String, ?> traits) {
        identify(String.valueOf(id), traits);
    }

    /** An event of your own. */
    public static void track(String event) {
        track(event, null);
    }

    /** An event of your own, with properties. The {@code revenue} property, in reais, becomes revenue. */
    public static void track(String event, Map<String, ?> properties) {
        Client c = on("track");
        if (c != null) c.track(event, properties);
    }

    /**
     * A screen view, for what does not count by itself. Each {@code Activity} already does and, with
     * {@code sh.fita:fita-android-androidx}, each {@code Fragment} and each route of Navigation.
     */
    public static void screen(String name) {
        Client c = on("screen");
        if (c != null) c.screen(name);
    }

    /** On or off. It answers right away, with the user's flags; without them, the {@code fallback}. */
    public static boolean flag(String name, boolean fallback) {
        Client c = on("flag");
        return c != null ? c.flag(name, fallback) : fallback;
    }

    /** The variant or the configuration value. Without the flags, the {@code fallback}. */
    public static String variant(String name, String fallback) {
        Client c = on("variant");
        return c != null ? c.variant(name, fallback) : fallback;
    }

    /**
     * {@code true} allows Analytics (for an app that started with {@code consent("pending")}); {@code false}
     * holds it again and deletes from the device its id, the visit and the saved flags.
     */
    public static void consent(boolean granted) {
        Client c = on("consent");
        if (c != null) c.consent(granted);
    }

    /**
     * Waits up to 1 s for the user's flags. {@code true} if they arrived. It blocks the caller: on the main
     * thread, use only a short timeout.
     */
    public static boolean ready() {
        return ready(1000);
    }

    /** Waits up to {@code timeoutMillis} for the user's flags. {@code true} if they arrived. */
    public static boolean ready(long timeoutMillis) {
        Client c = on("ready");
        return c != null && c.ready(timeoutMillis);
    }

    /** Sends what is in the queue and waits up to 2 s. {@code true} if everything was sent. */
    public static boolean flush() {
        return flush(2000);
    }

    /** Sends what is in the queue and waits up to {@code timeoutMillis}. */
    public static boolean flush(long timeoutMillis) {
        Client c = client;
        return c != null && c.flush(timeoutMillis);
    }

    /** {@code flush} for up to 2 s, then turns off: after it, calls do nothing. */
    public static boolean close() {
        return close(2000);
    }

    /**
     * {@code flush} for up to {@code timeoutMillis}, then turns off. What did not leave stays on the device,
     * for the next time the app turns the SDK on.
     */
    public static boolean close(long timeoutMillis) {
        Client c = client;
        if (c == null) return true;
        try {
            return c.close(timeoutMillis);
        } catch (Throwable e) {
            return false;
        }
    }

    // FitaBridge talks to the active client
    static Client current() {
        return client;
    }

    // for the integrations' tests: swaps the client (and returns the one that was there)
    static Client swap(Client next) {
        synchronized (LOCK) {
            Client before = client;
            client = next;
            return before;
        }
    }
}
