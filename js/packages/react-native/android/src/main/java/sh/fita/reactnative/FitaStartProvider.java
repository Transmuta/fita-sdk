package sh.fita.reactnative;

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
import android.os.Message;
import android.os.Process;
import android.os.SystemClock;
import android.view.View;
import android.view.ViewTreeObserver;
import androidx.annotation.NonNull;
import androidx.annotation.Nullable;
import com.facebook.react.bridge.Promise;
import com.facebook.react.bridge.ReactMarker;
import com.facebook.react.bridge.ReactMarkerConstants;
import java.lang.ref.WeakReference;
import java.util.List;
import java.util.concurrent.Executor;

/**
 * Sees the app start (docs/new-language.md, "The app's start"; the rules are in {@link Starts}). A provider because
 * Android creates it before the app's own code, and JavaScript, which only runs seconds later, has no way to know when
 * and why the process was born. It provides nothing, sends nothing and stores nothing: a start that ends before the
 * JavaScript SDK asks for it ({@link #next}) is thrown away.
 *
 * <p>The end is React Native's {@code CONTENT_APPEARED} (the first view of the app inside the activity) plus the drawing
 * that puts it on the screen.
 */
public final class FitaStartProvider extends ContentProvider {
    private static final Object LOCK = new Object();
    private static @Nullable Promise waiting;

    private final Handler main = new Handler(Looper.getMainLooper());
    private @Nullable Starts starts;
    private WeakReference<Activity> current = new WeakReference<>(null);

    /** The next start that ends goes to {@code promise}. Only the last one to ask gets it. */
    static void next(Promise promise) {
        synchronized (LOCK) {
            waiting = promise;
        }
    }

    /** The start it was given doesn't count: it waits for the next one, unless another one asked in the meantime. */
    private static void waitAgain(Promise promise) {
        synchronized (LOCK) {
            if (waiting == null) waiting = promise;
        }
    }

    @Override
    public boolean onCreate() {
        try {
            Context context = getContext();
            Context app = context == null ? null : context.getApplicationContext();
            if (!(app instanceof Application)) return true;
            starts = new Starts(Process.getStartElapsedRealtime(), bornForScreen(), (cold, from, to) -> ended(app, cold, from, to));
            ((Application) app).registerActivityLifecycleCallbacks(new Activities());
            ReactMarker.addListener((name, tag, instanceKey) -> {
                if (name == ReactMarkerConstants.CONTENT_APPEARED) onMain(this::contentAppeared);
            });
            // the first message after the app's onCreate
            main.post(() -> starts.ready(SystemClock.elapsedRealtime()));
        } catch (Throwable e) {
            // no start is measured, and the app carries on
            starts = null;
        }
        return true;
    }

    /** A process born for a push, a service, a job or an alarm has another importance. */
    private static boolean bornForScreen() {
        ActivityManager.RunningAppProcessInfo info = new ActivityManager.RunningAppProcessInfo();
        ActivityManager.getMyMemoryState(info);
        return info.importance == ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND;
    }

    private void onMain(Runnable run) {
        if (Looper.myLooper() == Looper.getMainLooper()) run.run();
        else main.post(run);
    }

    /** The view is in place: what is left is the drawing. */
    private void contentAppeared() {
        try {
            Activity activity = current.get();
            if (activity == null || activity.getWindow() == null) return;
            View decor = activity.getWindow().getDecorView();
            if (Build.VERSION.SDK_INT >= 29) {
                // the render thread's part included: the message after onDraw comes before the frame is ready
                decor.getViewTreeObserver().registerFrameCommitCallback(() -> onMain(this::drawn));
                decor.invalidate();
                return;
            }
            decor.getViewTreeObserver().addOnDrawListener(new ViewTreeObserver.OnDrawListener() {
                private boolean done;

                @Override
                public void onDraw() {
                    if (done) return;
                    done = true;
                    // in front of the queue: it runs right after this drawing is over
                    Message message = Message.obtain(main, () -> {
                        try {
                            // it can't be removed while it is being called
                            decor.getViewTreeObserver().removeOnDrawListener(this);
                        } catch (Throwable e) {
                            // it stays, and does nothing more
                        }
                        drawn();
                    });
                    main.sendMessageAtFrontOfQueue(message);
                }
            });
        } catch (Throwable e) {
            // this start is not measured
        }
    }

    private void drawn() {
        try {
            if (starts != null) starts.drawn(SystemClock.elapsedRealtime());
        } catch (Throwable e) {
            // the app carries on
        }
    }

    private static void ended(Context app, boolean cold, long from, long to) {
        Promise promise;
        synchronized (LOCK) {
            promise = waiting;
            waiting = null;
        }
        // the JavaScript SDK was not on yet: the start is thrown away
        if (promise == null) return;
        long at = System.currentTimeMillis() - (SystemClock.elapsedRealtime() - from);
        Executor background = FitaModule.background();
        background.execute(() -> {
            if (cold && startedForSomethingElse(app)) waitAgain(promise);
            else promise.resolve("{\"start\":\"" + (cold ? "cold" : "warm") + "\",\"at\":" + at + ",\"ms\":" + (to - from) + "}");
        });
    }

    /** From Android 15 on, the system says why it started the process. Off the main thread: it asks another process. */
    private static boolean startedForSomethingElse(Context app) {
        if (Build.VERSION.SDK_INT < 35) return false;
        try {
            ActivityManager manager = (ActivityManager) app.getSystemService(Context.ACTIVITY_SERVICE);
            List<ApplicationStartInfo> all = manager.getHistoricalProcessStartReasons(5);
            for (ApplicationStartInfo info : all) {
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

    private final class Activities implements Application.ActivityLifecycleCallbacks {
        // API 29 and later: before the activity's own onCreate
        @Override
        public void onActivityPreCreated(@NonNull Activity activity, @Nullable Bundle state) {
            created(activity);
        }

        @Override
        public void onActivityCreated(@NonNull Activity activity, @Nullable Bundle state) {
            if (Build.VERSION.SDK_INT < 29) created(activity);
        }

        private void created(Activity activity) {
            current = new WeakReference<>(activity);
            if (starts != null) starts.created(SystemClock.elapsedRealtime());
        }

        @Override
        public void onActivityStarted(@NonNull Activity activity) {
            if (starts != null) starts.started();
        }

        @Override
        public void onActivityResumed(@NonNull Activity activity) {
            current = new WeakReference<>(activity);
            if (starts != null) starts.resumed();
        }

        @Override
        public void onActivityPaused(@NonNull Activity activity) {}

        @Override
        public void onActivityStopped(@NonNull Activity activity) {
            if (starts != null) starts.stopped(activity.isChangingConfigurations());
        }

        @Override
        public void onActivitySaveInstanceState(@NonNull Activity activity, @NonNull Bundle state) {}

        @Override
        public void onActivityDestroyed(@NonNull Activity activity) {
            if (starts != null) starts.destroyed(SystemClock.elapsedRealtime(), activity.isChangingConfigurations());
        }
    }

    // ----- it provides nothing -----

    @Override
    public @Nullable Cursor query(@NonNull Uri uri, @Nullable String[] projection, @Nullable String selection, @Nullable String[] args, @Nullable String order) {
        return null;
    }

    @Override
    public @Nullable String getType(@NonNull Uri uri) {
        return null;
    }

    @Override
    public @Nullable Uri insert(@NonNull Uri uri, @Nullable ContentValues values) {
        return null;
    }

    @Override
    public int delete(@NonNull Uri uri, @Nullable String selection, @Nullable String[] args) {
        return 0;
    }

    @Override
    public int update(@NonNull Uri uri, @Nullable ContentValues values, @Nullable String selection, @Nullable String[] args) {
        return 0;
    }
}
