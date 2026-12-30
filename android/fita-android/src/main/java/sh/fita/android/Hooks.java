package sh.fita.android;

import android.app.Activity;
import android.app.ActivityManager;
import android.app.Application;
import android.os.Build;
import android.os.Bundle;
import android.os.SystemClock;

/**
 * What the SDK catches by itself on the device, through the framework (without AndroidX): screens and the app
 * launch through each {@code Activity} ({@code ActivityLifecycleCallbacks}), the app in the foreground and in
 * the background, the error nobody handled ({@code Thread.setDefaultUncaughtExceptionHandler}, chained to the
 * one already there) and the ANR watchdog.
 */
final class Hooks implements Application.ActivityLifecycleCallbacks {
    private final Client client;
    private final boolean screens;
    private final Watchdog watchdog;
    private int started;
    private boolean opening;
    private boolean cold = true;
    private boolean recreating; // one went away to come back with another configuration

    private Hooks(Client client, boolean screens, Watchdog watchdog) {
        this.client = client;
        this.screens = screens;
        this.watchdog = watchdog;
    }

    /** Installs the hooks that were not turned off. {@code app} is null when the context is not an app's. */
    static void install(Application app, Client client, FitaOptions o) {
        Watchdog watchdog = o.anr ? new Watchdog(client) : null;
        if (watchdog != null) client.onClose(watchdog::stop);
        if (app != null) {
            Hooks hooks = new Hooks(client, o.screens, watchdog);
            client.countsScreens(o.screens);
            // FitaBridge turns on after the app's screen has already opened (Dart and JavaScript start along
            // with it): the app is already in the foreground, and the watchdog starts now
            if (o.hybrid && inForeground()) {
                hooks.started = 1;
                hooks.cold = false;
                if (watchdog != null) watchdog.resume();
            }
            if (client.tracing() != null) {
                FitaStartProvider.listen((cold, from, to) -> client.started(cold, from, to, SystemClock.elapsedRealtime(), app));
                client.onClose(() -> FitaStartProvider.listen(null));
            } else {
                FitaStartProvider.stop();
            }
            app.registerActivityLifecycleCallbacks(hooks);
            client.onClose(() -> app.unregisterActivityLifecycleCallbacks(hooks));
        }
        if (o.captureUncaught) uncaught(client);
    }

    /**
     * The error nobody handled: it goes to the queue and to the device, and the SDK waits for the first attempt
     * to send it (up to 2 s). Then whoever was there before (on Android, the one that shows "the app has
     * stopped" and ends the process) receives the error as it would without the SDK.
     */
    @SuppressWarnings("ReferenceEquality") // the handler has no equals: it is ours, or it is not
    static void uncaught(Client client) {
        Thread.UncaughtExceptionHandler previous = Thread.getDefaultUncaughtExceptionHandler();
        Thread.UncaughtExceptionHandler handler = (t, e) -> {
            try {
                client.uncaught(e);
            } catch (Throwable ignored) {
                // the SDK never changes how the app closes
            }
            client.closing(true);
            try {
                if (previous != null) {
                    previous.uncaughtException(t, e);
                } else {
                    // with nobody there before, what Java would do: write the stack
                    System.err.print("Exception in thread \"" + t.getName() + "\" ");
                    e.printStackTrace(System.err);
                }
            } finally {
                client.closing(false); // a handler of the app's that carries on: the watchdog counts again
            }
        };
        Thread.setDefaultUncaughtExceptionHandler(handler);
        client.onClose(() -> {
            if (Thread.getDefaultUncaughtExceptionHandler() == handler) Thread.setDefaultUncaughtExceptionHandler(previous);
        });
    }

    // when in doubt, in the background: the watchdog starts when the first screen appears
    private static boolean inForeground() {
        try {
            ActivityManager.RunningAppProcessInfo info = new ActivityManager.RunningAppProcessInfo();
            ActivityManager.getMyMemoryState(info);
            return info.importance == ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND;
        } catch (Throwable e) {
            return false;
        }
    }

    /**
     * The screen name: {@code CheckoutActivity} and {@code CheckoutFragment} become {@code checkout}, and
     * {@code OrderDetailActivity}, {@code order-detail}.
     */
    static String screenName(String simpleName) {
        String base = simpleName;
        for (String suffix : new String[] {"Activity", "Fragment"}) {
            if (base.endsWith(suffix) && base.length() > suffix.length()) {
                base = base.substring(0, base.length() - suffix.length());
                break;
            }
        }
        StringBuilder out = new StringBuilder(base.length() + 4);
        for (int i = 0; i < base.length(); i++) {
            char c = base.charAt(i);
            if (Character.isUpperCase(c)) {
                char prev = i > 0 ? base.charAt(i - 1) : 0;
                char next = i + 1 < base.length() ? base.charAt(i + 1) : 0;
                boolean boundary = i > 0 && (Character.isLowerCase(prev) || Character.isDigit(prev)
                        || (Character.isUpperCase(prev) && Character.isLowerCase(next)));
                if (boundary) out.append('-');
                out.append(Character.toLowerCase(c));
            } else {
                out.append(c);
            }
        }
        return out.length() > 0 ? out.toString() : simpleName;
    }

    @Override
    public void onActivityStarted(Activity activity) {
        if (started++ == 0) {
            opening = true;
            client.foreground();
            if (watchdog != null) watchdog.resume();
        }
    }

    @Override
    public void onActivityResumed(Activity activity) {
        if (opening) {
            opening = false;
            long startMs = cold ? AndroidPlatform.sinceProcessStart() : -1;
            client.appOpen(cold, startMs);
            cold = false;
        }
        if (screens) {
            String name = screenName(activity.getClass().getSimpleName());
            if (!client.host(name, host -> host.resumed(activity, name))) client.appeared(name);
            client.watchDrawing(activity, 1);
        }
    }

    // before the activity's own onCreate, from API 29 on
    @Override
    public void onActivityPreCreated(Activity activity, Bundle savedInstanceState) {
        created();
    }

    /** Another {@code Activity} over the one in front is a new screen. The first one is the app's start, which has its own time. */
    private void created() {
        if (screens && started > 0 && !recreating) client.screenBegan(SystemClock.elapsedRealtime());
        recreating = false;
    }

    @Override
    public void onActivityStopped(Activity activity) {
        if (started > 0 && --started == 0) {
            if (watchdog != null) watchdog.pause();
            client.background();
        }
    }

    @Override
    public void onActivityCreated(Activity activity, Bundle savedInstanceState) {
        if (Build.VERSION.SDK_INT < 29) created();
        client.host(null, host -> host.created(activity));
    }

    @Override
    public void onActivityPaused(Activity activity) {
        client.host(null, host -> host.paused(activity));
    }

    @Override
    public void onActivitySaveInstanceState(Activity activity, Bundle outState) {}

    @Override
    public void onActivityDestroyed(Activity activity) {
        if (activity.isChangingConfigurations()) recreating = true;
    }
}
