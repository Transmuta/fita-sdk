package sh.fita.android.androidx;

import android.app.Activity;
import android.content.Context;
import android.os.SystemClock;
import androidx.fragment.app.DialogFragment;
import androidx.fragment.app.Fragment;
import androidx.fragment.app.FragmentActivity;
import androidx.fragment.app.FragmentManager;
import java.util.List;
import java.util.Map;
import java.util.WeakHashMap;
import sh.fita.android.FitaBridge;

/**
 * The Fragments of an {@code Activity}. A screen is one with a view that the {@code Activity} itself shows, or that a
 * {@code NavHostFragment} does. What only makes up a screen is left out: a Fragment inside another, a dialog, one without
 * a view and the {@code NavHostFragment} itself.
 *
 * <p>Fragment is the app's: without it, nothing here finds anything.
 */
final class Fragments {
    private Fragments() {}

    /** Runs something in the next turn of the main thread. */
    interface Next {
        void run(Runnable what);
    }

    /** Calls {@code changed} each time a Fragment of the {@code Activity}, at any depth, appears or leaves. */
    static void watch(Activity activity, Runnable changed, Next next) {
        try {
            if (!(activity instanceof FragmentActivity)) return;
            ((FragmentActivity) activity).getSupportFragmentManager().registerFragmentLifecycleCallbacks(new Watcher(activity, changed, next), true);
        } catch (LinkageError e) {
            // the app does not have Fragment
        }
    }

    private static final class Watcher extends FragmentManager.FragmentLifecycleCallbacks {
        private final Activity activity;
        private final Runnable changed;
        private final Next next;
        // the ones that came in this turn of the main thread, and when
        private final Map<Fragment, Long> coming = new WeakHashMap<>();

        Watcher(Activity activity, Runnable changed, Next next) {
            this.activity = activity;
            this.changed = changed;
            this.next = next;
        }

        /**
         * A new Fragment appears in the same turn it comes. One that does not is the page beside the one in front (a
         * {@code ViewPager2}), and it is not known when the user asks for it.
         */
        @Override
        public void onFragmentPreAttached(FragmentManager manager, Fragment fragment, Context context) {
            if (coming.isEmpty()) next.run(coming::clear);
            coming.put(fragment, SystemClock.elapsedRealtime());
        }

        @Override
        public void onFragmentResumed(FragmentManager manager, Fragment fragment) {
            Long from = coming.remove(fragment);
            if (from != null && isScreen(fragment)) FitaBridge.screenBegan(activity, from, 1);
            changed.run();
        }

        // the one below, which never left, is in front again
        @Override
        public void onFragmentPaused(FragmentManager manager, Fragment fragment) {
            changed.run();
        }
    }

    /** The screen the Fragments of the {@code Activity} show, or {@code null}. */
    static String screen(Activity activity) {
        try {
            if (!(activity instanceof FragmentActivity)) return null;
            Fragment top = top(((FragmentActivity) activity).getSupportFragmentManager());
            return top == null ? null : name(top);
        } catch (LinkageError e) {
            return null;
        }
    }

    // the one Navigation shows wins over one beside it (a player, a banner)
    private static Fragment top(FragmentManager manager) {
        Fragment inside = navigated(manager);
        if (inside != null) return inside;
        List<Fragment> all = manager.getFragments();
        for (int i = all.size() - 1; i >= 0; i--) {
            Fragment f = all.get(i);
            if (isView(f)) return f;
        }
        return null;
    }

    private static Fragment navigated(FragmentManager manager) {
        List<Fragment> all = manager.getFragments();
        for (int i = all.size() - 1; i >= 0; i--) {
            Fragment f = all.get(i);
            if (!shows(f)) continue;
            FragmentManager children = f.getChildFragmentManager();
            Fragment inside = Routes.isHost(f) ? top(children) : navigated(children);
            if (inside != null) return inside;
        }
        return null;
    }

    /** Could it be the screen? What is inside one that is not a host is only a part of it. */
    private static boolean isScreen(Fragment f) {
        Fragment parent = f.getParentFragment();
        return isView(f) && (parent == null || Routes.isHost(parent));
    }

    private static boolean isView(Fragment f) {
        return shows(f) && f.getView() != null && !Routes.isHost(f);
    }

    private static boolean shows(Fragment f) {
        return f.isResumed() && !f.isHidden() && !(f instanceof DialogFragment && ((DialogFragment) f).getShowsDialog());
    }

    /** The route's template, when Navigation has one, or the class's name. */
    private static String name(Fragment f) {
        String route = Routes.of(f.getParentFragment());
        if (route != null) return route;
        String name = f.getClass().getName();
        name = name.substring(Math.max(name.lastIndexOf('.'), name.lastIndexOf('$')) + 1);
        // an anonymous class has only a number
        return Character.isDigit(name.charAt(0)) ? null : FitaBridge.screenName(name);
    }
}
