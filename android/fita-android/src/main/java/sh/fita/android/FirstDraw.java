package sh.fita.android;

import android.app.Activity;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.Message;
import android.os.SystemClock;
import android.view.View;
import android.view.ViewGroup;
import android.view.ViewTreeObserver;
import android.view.Window;

/**
 * The next drawing of an {@code Activity} with the app's own content in it: an empty window does not count. On the main
 * thread, and without changing what is drawn.
 */
final class FirstDraw implements ViewTreeObserver.OnPreDrawListener {
    interface Done {
        /** In ms of {@code SystemClock.elapsedRealtime}, on the main thread. */
        void at(long now);
    }

    private final ViewGroup content;
    private final Done done;
    private final Handler main = new Handler(Looper.getMainLooper());
    private int left;

    FirstDraw(ViewGroup content, int draws, Done done) {
        this.content = content;
        this.left = draws;
        this.done = done;
    }

    /** {@code draws}: which of the next ones it is. Compose may only put the screen in place in the second. */
    static void watch(Activity activity, int draws, Done done) {
        ViewGroup content = content(activity);
        if (content != null) content.getViewTreeObserver().addOnPreDrawListener(new FirstDraw(content, draws, done));
    }

    /** Has it already appeared, with what the app put in it? */
    static boolean isLaidOut(Activity activity) {
        ViewGroup content = content(activity);
        return content != null && content.isLaidOut();
    }

    private static ViewGroup content(Activity activity) {
        // asking for the content would create the window's, and the app could no longer choose its features
        Window window = activity.getWindow();
        if (window != null && window.peekDecorView() == null) return null;
        View content = activity.findViewById(android.R.id.content);
        return content instanceof ViewGroup ? (ViewGroup) content : null;
    }

    @Override
    public boolean onPreDraw() {
        try {
            next();
        } catch (Throwable e) {
            // this one is not measured, and the app draws
        }
        return true;
    }

    private void next() {
        if (content.getChildCount() == 0) return;
        if (--left > 0) {
            content.postInvalidateOnAnimation(); // there may be nothing else to draw
            return;
        }
        ViewTreeObserver tree = content.getViewTreeObserver();
        tree.removeOnPreDrawListener(this);
        if (Build.VERSION.SDK_INT >= 29) {
            // the render thread's part included
            tree.registerFrameCommitCallback(() -> end(SystemClock.elapsedRealtime()));
        } else {
            tree.addOnDrawListener(new Last());
        }
    }

    private void end(long now) {
        main.post(() -> done.at(now));
    }

    /** Before API 29: the message right after the drawing, in front of the others. */
    private final class Last implements ViewTreeObserver.OnDrawListener {
        private boolean drawn;

        @Override
        public void onDraw() {
            if (drawn) return;
            drawn = true;
            main.sendMessageAtFrontOfQueue(Message.obtain(main, () -> {
                // it can't be removed while it is being called
                ViewTreeObserver tree = content.getViewTreeObserver();
                if (tree.isAlive()) tree.removeOnDrawListener(this);
                done.at(SystemClock.elapsedRealtime());
            }));
        }
    }
}
