package sh.fita.android.replay;

import android.app.Activity;
import android.app.Application;
import android.os.Build;
import android.os.Bundle;
import android.view.View;
import android.view.ViewTreeObserver;
import android.view.Window;
import android.view.WindowManager;
import android.view.inspector.WindowInspector;
import java.util.ArrayList;
import java.util.List;

/** The windows of the app that are on the screen, and when one of them draws. On the main thread. */
final class Windows implements Application.ActivityLifecycleCallbacks {
    interface Listener {
        /** Something was drawn, or appeared. */
        void drew();

        /** The window of an {@code Activity} is in front. */
        void front(Window window);
    }

    private final Listener listener;
    private final List<View> watched = new ArrayList<>();
    private final ViewTreeObserver.OnDrawListener draws = this::drew;
    private final ViewTreeObserver.OnWindowFocusChangeListener focus = has -> drew();
    private Activity activity;
    private long drawn;

    Windows(Listener listener) {
        this.listener = listener;
    }

    /** How many times something was drawn: the same number, and nothing changed. */
    long drawn() {
        return drawn;
    }

    Window front() {
        return activity == null ? null : activity.getWindow();
    }

    private void drew() {
        drawn++;
        listener.drew();
    }

    /**
     * What is in front, from back to front: the window of the {@code Activity}, and the dialogs and menus over it. Before
     * Android 10 there is no way to know of these. What is over other apps, or of the system, is not the app's screen.
     */
    List<View> roots() {
        Window front = front();
        List<View> out = new ArrayList<>();
        if (front == null || front.peekDecorView() == null) return out;
        out.add(front.peekDecorView());
        if (Build.VERSION.SDK_INT >= 29) {
            for (View each : WindowInspector.getGlobalWindowViews()) {
                WindowManager.LayoutParams how = how(each);
                if (how == null || how.type <= WindowManager.LayoutParams.TYPE_BASE_APPLICATION || how.type > WindowManager.LayoutParams.LAST_SUB_WINDOW) continue;
                if (each.getWindowVisibility() == View.VISIBLE && each.isShown()) out.add(each);
            }
        }
        for (View each : out) watch(each);
        return out;
    }

    static WindowManager.LayoutParams how(View root) {
        return root.getLayoutParams() instanceof WindowManager.LayoutParams ? (WindowManager.LayoutParams) root.getLayoutParams() : null;
    }

    private void watch(View root) {
        if (watched.contains(root)) return;
        for (int i = watched.size() - 1; i >= 0; i--) if (!watched.get(i).isAttachedToWindow()) watched.remove(i);
        ViewTreeObserver observer = root.getViewTreeObserver();
        if (!root.isAttachedToWindow() || !observer.isAlive()) return;
        observer.addOnDrawListener(draws);
        observer.addOnWindowFocusChangeListener(focus);
        watched.add(root);
    }

    void stop() {
        for (View root : watched) {
            ViewTreeObserver observer = root.getViewTreeObserver();
            if (!observer.isAlive()) continue;
            observer.removeOnDrawListener(draws);
            observer.removeOnWindowFocusChangeListener(focus);
        }
        watched.clear();
        activity = null;
    }

    /** {@code next} is in front. */
    void show(Activity next) {
        activity = next;
        listener.front(next.getWindow());
        View decor = next.getWindow().peekDecorView();
        if (decor != null) decor.post(this::drew); // attached by then
    }

    @Override
    public void onActivityResumed(Activity next) {
        try {
            show(next);
        } catch (Throwable e) {
            // never takes the app down
        }
    }

    @Override
    @SuppressWarnings("ReferenceEquality") // it is that same Activity
    public void onActivityStopped(Activity gone) {
        if (gone == activity) activity = null;
    }

    @Override
    public void onActivityCreated(Activity next, Bundle state) {}

    @Override
    public void onActivityStarted(Activity next) {}

    @Override
    public void onActivityPaused(Activity next) {}

    @Override
    public void onActivitySaveInstanceState(Activity next, Bundle state) {}

    @Override
    public void onActivityDestroyed(Activity next) {}
}
