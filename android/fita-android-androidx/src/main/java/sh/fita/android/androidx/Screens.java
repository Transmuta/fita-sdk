package sh.fita.android.androidx;

import android.app.Activity;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.view.View;
import android.view.Window;
import androidx.navigation.NavController;
import java.lang.ref.WeakReference;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Set;
import java.util.WeakHashMap;
import sh.fita.android.FitaBridge;

/**
 * Which screen is in front: the innermost of what the {@code Activity} shows. It is decided after the layout, and not
 * when something appears, because the order is not that of the nesting: the {@code Activity} appears first, its Fragments
 * right after, the Fragments inside a Fragment before it, and Compose only composes in the first layout.
 *
 * <p>Nothing is remembered from one time to the next: coming back from the background, from another {@code Activity} or
 * from a rotation, the answer is the same, and the core does not count the same screen twice in a row.
 *
 * <p>Everything here runs on the main thread.
 */
@SuppressWarnings("ReferenceEquality") // it is that same Activity, or that same controller
final class Screens implements FitaBridge.ScreenHost {
    /** Runs something once the {@code Activity} has its content in place. */
    interface Later {
        void run(Activity activity, Runnable what);
    }

    private static final class Followed {
        final WeakReference<NavController> controller;
        final WeakReference<Activity> owner;

        Followed(NavController controller, Activity owner) {
            this.controller = new WeakReference<>(controller);
            this.owner = new WeakReference<>(owner);
        }
    }

    private final Later later;
    private final Set<Activity> watched = Collections.newSetFromMap(new WeakHashMap<>());
    private final List<Followed> followed = new ArrayList<>();
    private WeakReference<Activity> latest = new WeakReference<>(null); // the last one created, or that appeared
    private WeakReference<Activity> front = new WeakReference<>(null); // the one that is resumed
    private String own; // the screen the Activity is, if there is nothing inside it
    private Runnable pending;

    Screens(Later later) {
        this.later = later;
    }

    /**
     * The first layout runs when the window gets its content, and a view that has no window yet keeps what is posted to it
     * until right after that. With the window already in place, it is the next turn of the main thread.
     */
    static void afterLayout(Activity activity, Runnable what) {
        Window window = activity.getWindow();
        View content = window == null ? null : window.peekDecorView();
        if (content == null || !content.post(what)) new Handler(Looper.getMainLooper()).post(what);
    }

    // ----- the Activity -----

    @Override
    public void created(Activity activity) {
        latest = new WeakReference<>(activity);
        watch(activity);
    }

    @Override
    public void resumed(Activity activity, String name) {
        latest = front = new WeakReference<>(activity);
        own = name;
        watch(activity); // it may have been created before install
        pending = null;
        decideLater(activity);
    }

    @Override
    public void paused(Activity activity) {
        if (front.get() != activity) return;
        // gone before its first layout (one that only opens another): it counts, as it does without this package
        if (own != null) decide(activity);
        front.clear();
        pending = null;
    }

    private void watch(Activity activity) {
        if (watched.add(activity)) Fragments.watch(activity, () -> changed(activity), what -> later.run(activity, what));
    }

    // ----- what is inside it -----

    /** A Fragment appeared, or left. */
    private void changed(Activity activity) {
        if (front.get() == activity) decideLater(activity);
    }

    void follow(NavController controller) {
        for (int i = followed.size() - 1; i >= 0; i--) {
            NavController known = followed.get(i).controller.get();
            if (known == controller) return;
            if (known == null) followed.remove(i);
        }
        Followed one = new Followed(controller, latest.get());
        followed.add(one);
        // it is called right away with the current destination, if there already is one
        controller.addOnDestinationChangedListener((from, destination, arguments) -> {
            Activity owner = one.owner.get();
            // with the Activity behind, it is the one that says it when it comes back
            if (owner == null || front.get() != owner || Routes.floats(destination)) return;
            String route = Routes.template(destination.getRoute());
            if (route == null) return;
            own = null;
            // what Compose composes for it may only be in the second drawing
            FitaBridge.screenBegan(owner, SystemClock.elapsedRealtime(), 2);
            FitaBridge.screen(route);
        });
    }

    // ----- the decision -----

    private void decideLater(Activity activity) {
        if (pending != null) return;
        Runnable now = new Runnable() {
            @Override
            public void run() {
                if (pending == this) decide(activity);
            }
        };
        pending = now;
        later.run(activity, now);
    }

    private void decide(Activity activity) {
        pending = null;
        if (front.get() != activity) return;
        String name = null;
        try {
            name = route(activity);
            if (name == null) name = Fragments.screen(activity);
        } catch (Throwable e) {
            // what is inside could not be read: the Activity is the screen
        }
        if (name == null) name = own;
        own = null;
        // null: a Fragment left, and nothing took its place yet
        if (name != null) FitaBridge.screen(name);
    }

    private String route(Activity activity) {
        for (int i = followed.size() - 1; i >= 0; i--) {
            Followed one = followed.get(i);
            NavController controller = one.controller.get();
            if (controller == null || one.owner.get() != activity || !Routes.shows(controller)) continue;
            String route = Routes.current(controller);
            if (route != null) return route;
        }
        return null;
    }
}
