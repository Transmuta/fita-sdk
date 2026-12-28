package sh.fita.android.androidx;

import androidx.lifecycle.Lifecycle;
import androidx.navigation.FloatingWindow;
import androidx.navigation.NavBackStackEntry;
import androidx.navigation.NavController;
import androidx.navigation.NavDestination;
import androidx.navigation.NavHost;
import sh.fita.android.FitaBridge;

/**
 * The routes of Navigation, always as the template the app declared: what fills it in ({@code orders/88231}) may be
 * personal data, and would make each order another screen.
 *
 * <p>Navigation is the app's: without it, no Fragment is a host.
 */
final class Routes {
    private Routes() {}

    /** Is it a {@code NavHostFragment}, or the app's own host? */
    static boolean isHost(Object fragment) {
        try {
            return fragment instanceof NavHost;
        } catch (LinkageError e) {
            return false; // the app does not have Navigation
        }
    }

    /** The current route of the host {@code fragment}, or {@code null} if it is not one, or if its graph has only ids. */
    static String of(Object fragment) {
        return isHost(fragment) ? current(((NavHost) fragment).getNavController()) : null;
    }

    /** Is what it shows on the screen? One whose Fragment or {@code Activity} left is not. */
    static boolean shows(NavController controller) {
        NavBackStackEntry entry = controller.getCurrentBackStackEntry();
        return entry != null && entry.getLifecycle().getCurrentState().isAtLeast(Lifecycle.State.STARTED);
    }

    /** The template of the current route; with a dialog open, that of the screen under it. */
    static String current(NavController controller) {
        NavDestination destination = controller.getCurrentDestination();
        if (floats(destination)) {
            NavBackStackEntry under = controller.getPreviousBackStackEntry();
            destination = under == null ? null : under.getDestination();
        }
        return destination == null || floats(destination) ? null : template(destination.getRoute());
    }

    /** A dialog or a bottom sheet, which opens over the screen. */
    static boolean floats(NavDestination destination) {
        return destination instanceof FloatingWindow;
    }

    /**
     * The screen of a route: {@code orders/{id}?tab={tab}} is {@code orders/{id}}. The route of a typed destination is the
     * full name of a class, and follows the rule of what comes from a class: {@code com.shop.Orders.Detail/{id}} is
     * {@code orders/detail/{id}}.
     */
    static String template(String route) {
        if (route == null) return null;
        int query = route.indexOf('?');
        String path = query < 0 ? route : route.substring(0, query);
        if (path.isEmpty()) return null;
        int slash = path.indexOf('/');
        String first = slash < 0 ? path : path.substring(0, slash);
        String name = typed(first);
        return name == null ? path : name + path.substring(first.length());
    }

    // com.shop.Orders.Detail: the package, in lowercase, and then classes. Null: it is the app's own text
    private static String typed(String text) {
        StringBuilder out = new StringBuilder();
        int packages = 0;
        for (String part : text.split("\\.", -1)) {
            if (part.isEmpty() || !Character.isJavaIdentifierStart(part.charAt(0))) return null;
            if (Character.isUpperCase(part.charAt(0))) {
                if (packages == 0) return null;
                if (out.length() > 0) out.append('/');
                out.append(FitaBridge.screenName(part));
            } else {
                if (out.length() > 0) return null;
                packages++;
            }
        }
        return out.length() == 0 ? null : out.toString();
    }
}
