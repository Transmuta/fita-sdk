package sh.fita.flutter;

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
import android.view.ViewGroup;
import android.view.ViewTreeObserver;
import io.flutter.embedding.android.FlutterView;
import java.lang.ref.WeakReference;
import java.util.List;

/**
 * Sees the app start (docs/new-language.md, "The app's start"; the rules are in {@link Starts}). A provider because
 * Android creates it before the app's own code, and Dart, which only runs later, has no way to know when and why the
 * process was born. It provides nothing, sends nothing and stores nothing: a start that ends before Dart asks for it is
 * thrown away.
 *
 * <p>The end is the first drawing of the activity's window with a frame of Flutter's in it. {@link FitaShPlugin} hears from
 * the engine when that frame is ready, and Flutter keeps the window from being drawn until then: the person only sees it
 * some frames later. Everything here runs on the main thread, except the question to the system.
 */
public final class FitaStartProvider extends ContentProvider {
    /** Who takes a start: the engine that drew it. */
    interface Taker {
        /** {@code at}: in ms since 1970. */
        void take(boolean cold, long at, long ms);
    }

    private static Starts starts;
    private static Context app;
    // of the activity whose first content was Flutter's
    private static WeakReference<View> window;
    // only while finish() runs
    private static Taker taker;

    /** The engine of {@code who} has its first frame ready. */
    static void drawn(Taker who) {
        if (starts == null) return;
        View decor = window == null ? null : window.get();
        if (!starts.isMeasuring() || decor == null) {
            finish(who, SystemClock.elapsedRealtime());
            return;
        }
        starts.appeared();
        ViewTreeObserver tree = decor.getViewTreeObserver();
        if (Build.VERSION.SDK_INT >= 29) {
            // the render thread's part included
            tree.registerFrameCommitCallback(() -> {
                long now = SystemClock.elapsedRealtime();
                onMain(() -> finish(who, now));
            });
        } else {
            tree.addOnDrawListener(new AfterDraw(decor, who));
        }
        // in a window that had already been drawn there may be nothing else to draw
        decor.invalidate();
    }

    private static void finish(Taker who, long now) {
        taker = who;
        try {
            starts.drawn(now);
        } finally {
            taker = null;
        }
    }

    private static void onMain(Runnable run) {
        if (Looper.myLooper() == Looper.getMainLooper()) run.run();
        else new Handler(Looper.getMainLooper()).post(run);
    }

    /** Before Android 10: the message right after the drawing, in front of the others. */
    private static final class AfterDraw implements ViewTreeObserver.OnDrawListener {
        private final View decor;
        private final Taker who;
        private boolean done;

        AfterDraw(View decor, Taker who) {
            this.decor = decor;
            this.who = who;
        }

        @Override
        public void onDraw() {
            if (done) return;
            done = true;
            Handler main = new Handler(Looper.getMainLooper());
            main.sendMessageAtFrontOfQueue(Message.obtain(main, () -> {
                long now = SystemClock.elapsedRealtime();
                // it can't be removed while it is being called
                decor.getViewTreeObserver().removeOnDrawListener(this);
                finish(who, now);
            }));
        }
    }

    /** An engine was already on the screen when the plugin got there. */
    static void drawnBefore() {
        if (starts != null) starts.drawnBefore();
    }

    @Override
    public boolean onCreate() {
        try {
            Context context = getContext();
            Context application = context == null ? null : context.getApplicationContext();
            if (!(application instanceof Application)) return true;
            app = application;
            // before Android 7, the system does not say when the process was born: no cold start
            boolean known = Build.VERSION.SDK_INT >= 24;
            long born = known ? Process.getStartElapsedRealtime() : 0;
            starts = new Starts(born, known && bornForScreen(), FitaStartProvider::ended);
            ((Application) application).registerActivityLifecycleCallbacks(new Activities());
            // the first message after the app's onCreate
            new Handler(Looper.getMainLooper()).post(() -> {
                if (starts != null) starts.ready(SystemClock.elapsedRealtime());
            });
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

    private static void ended(boolean cold, long from, long to) {
        final Taker who = taker;
        if (who == null) return;
        final long at = System.currentTimeMillis() - (SystemClock.elapsedRealtime() - from);
        final long ms = to - from;
        if (!cold || Build.VERSION.SDK_INT < 35) {
            who.take(cold, at, ms);
            return;
        }
        // off the main thread: it asks another process
        final Handler main = new Handler(Looper.getMainLooper());
        FitaShPlugin.background("fita-start", () -> {
            if (startedForScreen()) main.post(() -> who.take(true, at, ms));
        });
    }

    /** From Android 15 on, the system says why it started the process. */
    private static boolean startedForScreen() {
        try {
            ActivityManager manager = (ActivityManager) app.getSystemService(Context.ACTIVITY_SERVICE);
            List<ApplicationStartInfo> all = manager.getHistoricalProcessStartReasons(5);
            for (ApplicationStartInfo info : all) {
                if (info.getPid() != Process.myPid()) continue;
                int reason = info.getReason();
                return reason == ApplicationStartInfo.START_REASON_LAUNCHER
                        || reason == ApplicationStartInfo.START_REASON_LAUNCHER_RECENTS
                        || reason == ApplicationStartInfo.START_REASON_START_ACTIVITY;
            }
        } catch (Throwable e) {
            // without its answer, the importance at birth decides
        }
        return true;
    }

    private static final class Activities implements Application.ActivityLifecycleCallbacks {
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
            try {
                if (starts.isMeasuring()) watchContent(activity);
            } catch (Throwable e) {
                // without knowing what comes first, there is no start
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

    /** Says whether the first content of the activity has Flutter in it: an engine can be ready long before it is shown. */
    private static void watchContent(Activity activity) {
        final View decor = activity.getWindow().peekDecorView();
        if (decor == null) return;
        // not OnDraw: before Android 8, one added before the window is attached is lost
        decor.getViewTreeObserver().addOnPreDrawListener(new ViewTreeObserver.OnPreDrawListener() {
            @Override
            public boolean onPreDraw() {
                try {
                    View content = decor.findViewById(android.R.id.content);
                    // an empty window is not content yet
                    if (starts.isMeasuring() && content instanceof ViewGroup && ((ViewGroup) content).getChildCount() == 0) return true;
                    if (starts.isMeasuring()) {
                        boolean isFlutter = hasFlutter(decor);
                        starts.content(isFlutter);
                        if (isFlutter) window = new WeakReference<>(decor);
                    }
                    decor.getViewTreeObserver().removeOnPreDrawListener(this);
                } catch (Throwable e) {
                    // the app draws as if this were not here
                }
                return true;
            }
        });
    }

    private static boolean hasFlutter(View view) {
        if (view.getVisibility() != View.VISIBLE) return false;
        if (view instanceof FlutterView) return true;
        if (!(view instanceof ViewGroup)) return false;
        ViewGroup group = (ViewGroup) view;
        for (int i = 0; i < group.getChildCount(); i++) {
            if (hasFlutter(group.getChildAt(i))) return true;
        }
        return false;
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
