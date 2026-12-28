package sh.fita.android.androidx;

import android.app.Activity;
import androidx.fragment.app.DialogFragment;
import androidx.fragment.app.Fragment;
import androidx.fragment.app.FragmentActivity;
import androidx.fragment.app.FragmentManager;
import java.util.List;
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

    /** Calls {@code changed} each time a Fragment of the {@code Activity}, at any depth, appears or leaves. */
    static void watch(Activity activity, Runnable changed) {
        try {
            if (!(activity instanceof FragmentActivity)) return;
            ((FragmentActivity) activity).getSupportFragmentManager().registerFragmentLifecycleCallbacks(new Watcher(changed), true);
        } catch (LinkageError e) {
            // the app does not have Fragment
        }
    }

    private static final class Watcher extends FragmentManager.FragmentLifecycleCallbacks {
        private final Runnable changed;

        Watcher(Runnable changed) {
            this.changed = changed;
        }

        @Override
        public void onFragmentResumed(FragmentManager manager, Fragment fragment) {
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
            if (shows(f) && f.getView() != null && !Routes.isHost(f)) return f;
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
