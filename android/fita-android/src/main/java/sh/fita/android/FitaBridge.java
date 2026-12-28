package sh.fita.android;

import android.app.Activity;
import android.content.Context;
import java.io.File;
import java.util.List;
import java.util.Map;

/**
 * For Fita's own packages that run on top of this one (the Flutter one, the React Native one,
 * {@code fita-android-timber}, {@code fita-android-ndk}), and not for the app.
 *
 * <p>Those SDKs send Analytics, logs, errors and flags their own way. From here, they only want what cannot be
 * caught from outside Android: the error that takes the process down in the Java part of the app and the
 * blocked main thread (the ANR). In {@link #start} mode, this SDK sends no events, saves no device id, fetches
 * no flags and counts no screens: only the crash and the ANR, with the user, the variants and the screen the
 * outer SDK passes through {@link #scope}.
 */
public final class FitaBridge {
    private FitaBridge() {}

    /** Turns the SDK on only for crashes and ANRs. The key, the host and the rest come from the outer SDK. */
    public static void start(Context context, FitaOptions options) {
        FitaOptions o = options != null ? options : new FitaOptions();
        o.hybrid = true;
        o.screens = false;
        Fita.init(context, o);
    }

    /**
     * Who the user is ({@code null} before {@code identify}), the variants they saw ({@code name -> variant})
     * and the current screen: what crashes and ANRs carry.
     */
    public static void scope(String userId, Map<String, String> flags, String screen) {
        try {
            Client c = Fita.current();
            if (c != null) c.scope(userId, flags, screen);
        } catch (Throwable e) {
            // never takes the app down
        }
    }

    // ----- for sh.fita:fita-android-timber -----

    /** Would a log at this level leave? Then its text is worth writing. */
    public static boolean logs(String level) {
        Client c = Fita.current();
        return c == null || c.logs(level);
    }

    /**
     * An argument of a log's text, before it becomes one: a copy of a map, a list or an array without what never leaves
     * the app. In the text, the end of a value with a comma could no longer be told.
     */
    public static Object clean(Object argument) {
        Client c = Fita.current();
        return c == null ? argument : c.clean(argument);
    }

    // ----- for sh.fita:fita-android-androidx -----

    /** Whoever knows what is inside an {@code Activity}, and so decides which screen it shows. On the main thread. */
    public interface ScreenHost {
        /** The {@code Activity} was created: what is inside it can be followed from here on. */
        void created(Activity activity);

        /**
         * The {@code Activity} appeared, and {@code name} is the screen it would be. Nothing was counted: the host calls
         * {@link Fita#screen} with this name or with that of what is inside.
         */
        void resumed(Activity activity, String name);

        /** The {@code Activity} is no longer the one in front. */
        void paused(Activity activity);
    }

    /**
     * Hands the screens over to {@code host}. {@code false} with the SDK off, or if the app turned the screens off
     * ({@link FitaOptions#screens}).
     */
    public static boolean onScreens(ScreenHost host) {
        Client c = Fita.current();
        return c != null && c.onScreens(host);
    }

    /** The screen name of a class: {@code OrderDetailFragment} is {@code order-detail}. */
    public static String screenName(String simpleName) {
        return Hooks.screenName(simpleName);
    }

    // ----- for sh.fita:fita-android-ndk -----

    /** What a native crash needs to carry, on each change. Inside the signal there is no way to ask. */
    public interface ScopeListener {
        /** The current user, variants, screen, version and device, in JSON. */
        void changed(byte[] json);

        /** The SDK was turned off. */
        void closed();
    }

    /** The folder of the crash records, or {@code null} with the SDK off. */
    public static File crashDir() {
        Client c = Fita.current();
        return c != null ? c.crashDir() : null;
    }

    /** Registers whoever follows the scope: it is called now, and on each change. {@code false} with the SDK off. */
    public static boolean onScope(ScopeListener listener) {
        Client c = Fita.current();
        return c != null && c.onScope(listener);
    }

    /**
     * Sends the crash from last time: the exception and the images in Sentry's format, and the scope as the
     * {@link ScopeListener} received it. {@code true} once it is in the queue, saved on the device.
     */
    public static boolean sendCrash(String id, Map<String, Object> exception, List<Map<String, Object>> images, double time,
            Map<String, Object> extra, String scope) {
        Client c = Fita.current();
        return c != null && c.sendCrash(id, exception, images, time, extra, scope);
    }
}
