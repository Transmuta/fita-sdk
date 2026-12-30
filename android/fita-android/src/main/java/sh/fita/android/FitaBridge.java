package sh.fita.android;

import android.app.Activity;
import android.content.Context;
import java.io.File;
import java.util.List;
import java.util.Map;

/**
 * For Fita's own packages that run on top of this one (the Flutter one, the React Native one,
 * {@code fita-android-timber}, {@code fita-android-okhttp}, {@code fita-android-ndk}…), and not for the app.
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

    /**
     * The outer SDK's visit, which the session recording belongs to: the device's id, the visit's and when it began, in
     * ms. {@code null} ids: the user did not consent, and nothing is recorded.
     */
    public static void visit(String visitorId, String sessionId, long startedAt) {
        try {
            Client c = Fita.current();
            if (c != null) c.visit(visitorId, sessionId, startedAt);
        } catch (Throwable e) {
            // never takes the app down
        }
    }

    /** An error the outer SDK sent, for the session recording to show when it happened. */
    public static void failed(String message, String where) {
        Client c = Fita.current();
        if (c != null) c.failed(message, where);
    }

    // ----- for sh.fita:fita-android-replay -----

    /** Whoever takes the pictures of the session recording. The calls come from any thread, and none may wait. */
    public interface ReplayListener {
        /**
         * The visit, and what Fita wants of it ({@code replay} in {@code GET /v1/app}). A {@code null} visitor: nothing may
         * be recorded, not even in memory, and what there is must go.
         */
        void visit(String visitorId, String sessionId, long startedAt, Map<String, Object> wanted);

        /** The screen in front, with its name as it goes to Fita; empty before the first one. */
        void screen(String path);

        /** An error that is on its way to Fita. The app may be about to close: when this returns, all is in the queue. */
        void error(String message, String where);

        /** The app came to the front, or left it: when this returns, all is in the queue. */
        void foreground(boolean now);

        /** The SDK was turned off. */
        void closed();
    }

    /** What the recording asks of the SDK. */
    public interface ReplayLink {
        /** There will be something to send. {@code wifiOnly}: it waits on the device until there is Wi-Fi. */
        void open(boolean wifiOnly);

        /** A chunk, in the format it is sent in. */
        void send(Map<String, Object> chunk);

        /** The user, or an empty text. */
        String personId();

        String env();

        /** What {@link #save} kept, also in another launch. */
        Map<String, Object> saved();

        void save(Map<String, Object> state);

        /** A warning in Logcat, at most one a minute for each topic. */
        void warn(String topic, String message);
    }

    /** Hands the session recording over to {@code listener}. {@code null} with the SDK off, or when nothing is sent. */
    public static ReplayLink onReplay(ReplayListener listener) {
        Client c = Fita.current();
        return c == null ? null : c.onReplay(listener);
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
         * {@link FitaBridge#screen} with this name or with that of what is inside.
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

    /** The screen the host saw appear. Unlike {@link Fita#screen}, how long it took may be known ({@link #screenBegan}). */
    public static void screen(String name) {
        Client c = Fita.current();
        if (c != null) c.appeared(name);
    }

    /**
     * Something inside {@code activity} brings another screen, since {@code from} (in ms of
     * {@code SystemClock.elapsedRealtime}): it ends in the {@code draws}-th drawing from now. Before the {@code Activity}
     * itself appears, what is inside it is part of it, and nothing begins here.
     */
    public static void screenBegan(Activity activity, long from, int draws) {
        Client c = Fita.current();
        if (c != null) c.screenBegan(activity, from, draws);
    }

    /** The screen name of a class: {@code OrderDetailFragment} is {@code order-detail}. */
    public static String screenName(String simpleName) {
        return Hooks.screenName(simpleName);
    }

    // ----- for sh.fita:fita-android-okhttp -----

    /** A request of the app's, from its beginning. Only the first end counts, and none throws. */
    public interface Call {
        /** The header, with the ids of the request's own span. */
        String traceparent();

        /** The answer began to arrive. */
        void answered(int status);

        /** There was none. {@code aborted}: the app gave up. */
        void failed(Throwable error, boolean aborted);
    }

    /** A request is about to go out. {@code null}: nobody measures it, and there is nothing to do. */
    public static Call request(String method, String url) {
        Client c = Fita.current();
        return c == null ? null : c.request(method, url);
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
