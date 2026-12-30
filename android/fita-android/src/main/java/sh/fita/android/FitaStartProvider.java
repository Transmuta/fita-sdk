package sh.fita.android;

import android.app.Activity;
import android.app.ActivityManager;
import android.app.Application;
import android.app.ApplicationStartInfo;
import android.content.ContentProvider;
import android.content.ContentValues;
import android.content.Context;
import android.database.Cursor;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.Process;
import android.os.SystemClock;

/**
 * Sees the app start (docs/new-language.md, "The app's start"; the rules are in {@link Starts}). A provider because
 * Android creates it before the app's own code, and {@link Fita#init} may come too late to know when and why the process
 * was born. It provides nothing, sends nothing and stores nothing: a start that ends with the SDK off is thrown away.
 */
public final class FitaStartProvider extends ContentProvider {
    /** A start that ended, in ms of {@code SystemClock.elapsedRealtime}. */
    interface Listener {
        void ended(boolean cold, long from, long to);
    }

    private static FitaStartProvider current; // only on the main thread, like everything here
    private static Listener listener;

    private Application app;
    private Starts starts;
    private Activities activities;

    /** Android creates it. */
    public FitaStartProvider() {}

    /** Who gets the starts from now on; {@code null}, nobody. */
    static void listen(Listener next) {
        listener = next;
    }

    /** Nobody will ever want them: the app's activities are not followed anymore. */
    static void stop() {
        FitaStartProvider provider = current;
        current = null;
        listener = null;
        if (provider != null) provider.app.unregisterActivityLifecycleCallbacks(provider.activities);
    }

    @Override
    public boolean onCreate() {
        try {
            Context context = getContext();
            Context whole = context == null ? null : context.getApplicationContext();
            if (!(whole instanceof Application)) return true;
            watch((Application) whole, new Handler(Looper.getMainLooper())::post);
        } catch (Throwable e) {
            // no start is measured, and the app carries on
        }
        return true;
    }

    /** Runs something once the main thread is done with what it is doing. */
    interface Next {
        void run(Runnable what);
    }

    void watch(Application whole, Next next) {
        app = whole;
        // before API 24 there is no way to know when the process was born: only the warm ones are measured
        boolean known = Build.VERSION.SDK_INT >= 24;
        long born = known ? Process.getStartElapsedRealtime() : 0;
        starts = new Starts(born, known && bornForScreen(), (cold, from, to) -> {
            if (listener != null) listener.ended(cold, from, to);
        });
        activities = new Activities(starts);
        app.registerActivityLifecycleCallbacks(activities);
        current = this;
        // the first message after the app's onCreate
        next.run(() -> starts.ready(SystemClock.elapsedRealtime()));
    }

    /** A process born for a push, a service, a job or an alarm has another importance. */
    private static boolean bornForScreen() {
        ActivityManager.RunningAppProcessInfo info = new ActivityManager.RunningAppProcessInfo();
        ActivityManager.getMyMemoryState(info);
        return info.importance == ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND;
    }

    /** From Android 15 on, the system says why it started the process. Off the main thread: it asks another process. */
    static boolean startedForSomethingElse(Context app) {
        if (Build.VERSION.SDK_INT < 35) return false;
        try {
            ActivityManager manager = (ActivityManager) app.getSystemService(Context.ACTIVITY_SERVICE);
            for (ApplicationStartInfo info : manager.getHistoricalProcessStartReasons(5)) {
                if (info.getPid() != Process.myPid()) continue;
                int reason = info.getReason();
                return reason != ApplicationStartInfo.START_REASON_LAUNCHER
                        && reason != ApplicationStartInfo.START_REASON_LAUNCHER_RECENTS
                        && reason != ApplicationStartInfo.START_REASON_START_ACTIVITY;
            }
        } catch (Throwable e) {
            // without its answer, the importance at birth decides
        }
        return false;
    }

    /** What the rules need to know. An error here never reaches the app. */
    static final class Activities implements Application.ActivityLifecycleCallbacks {
        final Starts starts;

        Activities(Starts starts) {
            this.starts = starts;
        }

        // API 29 and later: before the activity's own onCreate
        @Override
        public void onActivityPreCreated(Activity activity, Bundle state) {
            starts.created(SystemClock.elapsedRealtime());
        }

        @Override
        public void onActivityCreated(Activity activity, Bundle state) {
            if (Build.VERSION.SDK_INT < 29) starts.created(SystemClock.elapsedRealtime());
        }

        @Override
        public void onActivityStarted(Activity activity) {
            starts.started();
        }

        @Override
        public void onActivityResumed(Activity activity) {
            starts.resumed();
            if (!starts.isWaiting()) return;
            try {
                FirstDraw.watch(activity, 1, starts::drawn);
            } catch (Throwable e) {
                // this start is not measured
            }
        }

        @Override
        public void onActivityPaused(Activity activity) {}

        @Override
        public void onActivityStopped(Activity activity) {
            starts.stopped(activity.isChangingConfigurations());
        }

        @Override
        public void onActivitySaveInstanceState(Activity activity, Bundle state) {}

        @Override
        public void onActivityDestroyed(Activity activity) {
            starts.destroyed(SystemClock.elapsedRealtime(), activity.isChangingConfigurations());
        }
    }

    // ----- it provides nothing -----

    @Override
    public Cursor query(Uri uri, String[] projection, String selection, String[] args, String order) {
        return null;
    }

    @Override
    public String getType(Uri uri) {
        return null;
    }

    @Override
    public Uri insert(Uri uri, ContentValues values) {
        return null;
    }

    @Override
    public int delete(Uri uri, String selection, String[] args) {
        return 0;
    }

    @Override
    public int update(Uri uri, ContentValues values, String selection, String[] args) {
        return 0;
    }
}
