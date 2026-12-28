package sh.fita.android.androidx;

import android.util.Log;
import androidx.navigation.NavController;
import sh.fita.android.FitaBridge;

/**
 * The screens that are not an {@code Activity}: each {@code Fragment}, and each route of Navigation, in Fragments and in
 * Compose.
 *
 * <pre>{@code
 * Fita.init(this, "fita_br_pub_…")
 * FitaScreens.install()
 *
 * // in Compose, where the NavController is created
 * val nav = FitaScreens.follow(rememberNavController())
 * }</pre>
 *
 * <p>One screen counts at a time, the innermost: the {@code Activity} that only holds a Fragment or a {@code NavHost} is
 * not a screen. A route goes as its template ({@code orders/{id}}), never with the values, which may be personal data.
 */
public final class FitaScreens {
    private static final String TAG = "fita";
    private static Screens screens;
    private static boolean warned;

    private FitaScreens() {}

    /**
     * Turns it on. Call it after {@code Fita.init}, in {@code Application.onCreate}. {@code true} if it did; it never
     * throws into the app.
     */
    public static synchronized boolean install() {
        try {
            if (screens == null) screens = new Screens(Screens::afterLayout);
            if (FitaBridge.onScreens(screens)) return true;
            Log.w(TAG, "FitaScreens.install did nothing: call it after Fita.init, and without screens(false).");
        } catch (Throwable e) {
            quietly("the screens of Fragments and Navigation did not turn on, the app carries on: ", e);
        }
        return false;
    }

    /**
     * Counts each destination of {@code controller}, and returns it. Only Compose needs it (and any {@code NavController}
     * outside a {@code NavHostFragment}, whose destinations already count). It may be called again with the same one, as
     * happens on each recomposition.
     */
    public static synchronized <T extends NavController> T follow(T controller) {
        try {
            if (screens != null) {
                screens.follow(controller);
            } else if (!warned) {
                warned = true;
                Log.w(TAG, "FitaScreens.follow without FitaScreens.install: the routes are not counted.");
            }
        } catch (Throwable e) {
            quietly("the routes of a NavController are not counted, the app carries on: ", e);
        }
        return controller;
    }

    private static void quietly(String what, Throwable e) {
        try {
            Log.w(TAG, what + e);
        } catch (Throwable ignored) {
            // not even the warning takes the app down
        }
    }

    // for the tests: another host, which decides when the layout is done
    static synchronized void use(Screens next) {
        screens = next;
    }
}
