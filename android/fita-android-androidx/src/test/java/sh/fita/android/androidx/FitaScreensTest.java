package sh.fita.android.androidx;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertTrue;

import android.app.Activity;
import android.content.Context;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.LayoutInflater;
import android.view.View;
import android.view.ViewGroup;
import androidx.arch.core.executor.ArchTaskExecutor;
import androidx.arch.core.executor.TaskExecutor;
import androidx.fragment.app.DialogFragment;
import androidx.fragment.app.Fragment;
import androidx.fragment.app.FragmentActivity;
import androidx.fragment.app.FragmentController;
import androidx.fragment.app.FragmentHostCallback;
import androidx.fragment.app.FragmentManager;
import androidx.lifecycle.Lifecycle;
import androidx.lifecycle.LifecycleOwner;
import androidx.lifecycle.LifecycleRegistry;
import androidx.lifecycle.ViewModelStore;
import androidx.navigation.FloatingWindow;
import androidx.navigation.NavController;
import androidx.navigation.NavDestination;
import androidx.navigation.NavGraph;
import androidx.navigation.NavGraphNavigator;
import androidx.navigation.NavHost;
import androidx.navigation.NavOptions;
import androidx.navigation.Navigator;
import java.io.File;
import java.lang.reflect.Field;
import java.util.ArrayDeque;
import java.util.Arrays;
import java.util.Deque;
import java.util.List;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;
import sh.fita.android.FitaOptions;
import sh.fita.android.Recorder;

/**
 * Which screens arrive, and in which order, with the real FragmentManager and the real NavController of the minimum
 * versions, and the life cycle played by the test: the {@code Activity} here is the shell in {@code android.jar}. The
 * real one, with Compose and with R8, is the test on the device ({@code e2e/android.sh screens}).
 */
class FitaScreensTest {
    @TempDir File tmp;
    Recorder fita;
    final Deque<Runnable> layouts = new ArrayDeque<>();

    /** An Activity with the real FragmentManager. */
    static class MainActivity extends FragmentActivity {
        final FragmentController fragments = FragmentController.createController(new FragmentHostCallback<Activity>(this, new Handler((Looper) null), 0) {
            @Override
            public Activity onGetHost() {
                return MainActivity.this;
            }

            @Override
            public LayoutInflater onGetLayoutInflater() {
                return null;
            }
        });

        MainActivity() {
            fragments.attachHost(null);
            fragments.dispatchCreate();
        }

        @Override
        public FragmentManager getSupportFragmentManager() {
            return fragments.getSupportFragmentManager();
        }

        @Override
        public Context getApplicationContext() {
            return this;
        }

        final Content content = new Content();

        @Override
        @SuppressWarnings("unchecked")
        public <T extends View> T findViewById(int id) {
            return (T) content;
        }
    }

    /** What the core looks at to know if the Activity already appeared, and how many times it did. */
    static class Content extends ViewGroup {
        int asked;

        Content() {
            super(null);
        }

        @Override
        public boolean isLaidOut() {
            asked++;
            return true;
        }

        @Override
        protected void onLayout(boolean changed, int l, int t, int r, int b) {}
    }

    static class BrokenActivity extends FragmentActivity {
        @Override
        public FragmentManager getSupportFragmentManager() {
            throw new IllegalStateException("broken");
        }
    }

    static class CartActivity extends Activity {}

    /** One with a view, unless the class says otherwise. */
    public static class Screen extends Fragment {
        @Override
        public View onCreateView(LayoutInflater inflater, ViewGroup container, Bundle saved) {
            return new View(null);
        }

        @Override
        public LayoutInflater onGetLayoutInflater(Bundle saved) {
            return null;
        }
    }

    public static class OrdersFragment extends Screen {}

    public static class OrderDetailFragment extends Screen {}

    public static class PlayerFragment extends Screen {}

    public static class HeadlessFragment extends Fragment {
        @Override
        public LayoutInflater onGetLayoutInflater(Bundle saved) {
            return null;
        }
    }

    public static class CouponFragment extends DialogFragment {
        @Override
        public View onCreateView(LayoutInflater inflater, ViewGroup container, Bundle saved) {
            return new View(null);
        }

        @Override
        public LayoutInflater onGetLayoutInflater(Bundle saved) {
            return null;
        }
    }

    public static class HostFragment extends Screen implements NavHost {
        final NavController nav = new Nav(this);

        @Override
        public NavController getNavController() {
            return nav;
        }
    }

    /** A NavController whose Fragments are put in place by the test. */
    static class Nav extends NavController {
        Nav(LifecycleOwner owner) {
            super(new MainActivity());
            setLifecycleOwner(owner);
            setViewModelStore(new ViewModelStore());
        }
    }

    @Navigator.Name("screen")
    static class ScreenNavigator extends Navigator<NavDestination> {
        @Override
        public NavDestination createDestination() {
            return new NavDestination(this);
        }

        @Override
        public NavDestination navigate(NavDestination destination, Bundle args, NavOptions options, Extras extras) {
            return destination;
        }

        @Override
        public boolean popBackStack() {
            return true;
        }
    }

    static class Dialog extends NavDestination implements FloatingWindow {
        Dialog(ScreenNavigator navigator) {
            super(navigator);
        }
    }

    // the destinations by id: 1 to n in the order of the routes; "dialog:…" is one that floats
    static void graph(NavController nav, String... routes) {
        ScreenNavigator navigator = new ScreenNavigator();
        nav.getNavigatorProvider().addNavigator(navigator);
        NavGraph graph = new NavGraph(nav.getNavigatorProvider().getNavigator(NavGraphNavigator.class));
        graph.setId(100);
        for (int i = 0; i < routes.length; i++) {
            boolean dialog = routes[i] != null && routes[i].startsWith("dialog:");
            NavDestination d = dialog ? new Dialog(navigator) : navigator.createDestination();
            d.setId(i + 1);
            if (routes[i] != null) route(d, dialog ? routes[i].substring(7) : routes[i]);
            graph.addDestination(d);
        }
        graph.setStartDestination(1);
        nav.setGraph(graph);
    }

    // setRoute needs the real Uri, which the JVM does not have
    static void route(NavDestination d, String route) {
        try {
            Object owner = d;
            if (Arrays.stream(NavDestination.class.getDeclaredFields()).noneMatch(f -> f.getName().equals("route"))) {
                // Navigation 2.9 on
                Field impl = NavDestination.class.getDeclaredField("impl");
                impl.setAccessible(true);
                owner = impl.get(d);
            }
            Field f = owner == d ? NavDestination.class.getDeclaredField("route") : owner.getClass().getDeclaredField("route");
            f.setAccessible(true);
            f.set(owner, route);
        } catch (ReflectiveOperationException e) {
            throw new AssertionError(e);
        }
    }

    @BeforeEach
    void start() {
        ArchTaskExecutor.getInstance().setDelegate(new TaskExecutor() {
            @Override
            public void executeOnDiskIO(Runnable runnable) {
                runnable.run();
            }

            @Override
            public void postToMainThread(Runnable runnable) {
                runnable.run();
            }

            @Override
            public boolean isMainThread() {
                return true;
            }
        });
        start(new FitaOptions());
    }

    private void start(FitaOptions options) {
        start(options, null);
    }

    private void start(FitaOptions options, Double traces) {
        if (fita != null) fita.close();
        fita = new Recorder(new File(tmp, "fita" + traces), options, traces);
        FitaScreens.use(new Screens((activity, what) -> layouts.add(what)));
    }

    @AfterEach
    void stop() {
        FitaScreens.use(null);
        fita.close();
        ArchTaskExecutor.getInstance().setDelegate(null);
    }

    void layout() {
        while (!layouts.isEmpty()) layouts.poll().run();
    }

    // Android's order: the Activity, then its Fragments, then the layout
    void open(Activity a) {
        fita.activities().onActivityCreated(a, null);
        reopen(a);
    }

    void reopen(Activity a) {
        fita.activities().onActivityStarted(a);
        if (a instanceof MainActivity) ((MainActivity) a).fragments.dispatchActivityCreated();
        if (a instanceof MainActivity) ((MainActivity) a).fragments.dispatchStart();
        fita.activities().onActivityResumed(a);
        if (a instanceof MainActivity) ((MainActivity) a).fragments.dispatchResume();
        layout();
    }

    void leave(Activity a) {
        fita.activities().onActivityPaused(a);
        if (a instanceof MainActivity) ((MainActivity) a).fragments.dispatchPause();
        fita.activities().onActivityStopped(a);
        if (a instanceof MainActivity) ((MainActivity) a).fragments.dispatchStop();
        layout();
    }

    static void add(FragmentManager fm, Fragment f, String tag) {
        fm.beginTransaction().add(f, tag).commitNow();
    }

    void screens(String... expected) throws Exception {
        assertEquals(Arrays.asList(expected), fita.screens());
    }

    // ----- Fragments -----

    @Test
    void theFragmentIsTheScreenAndNotTheActivityThatHoldsIt() throws Exception {
        assertTrue(FitaScreens.install() && FitaScreens.install());
        MainActivity main = new MainActivity();
        Fragment orders = new OrdersFragment();
        add(main.getSupportFragmentManager(), orders, "a");
        open(main);
        main.getSupportFragmentManager().beginTransaction().remove(orders).add(new OrderDetailFragment(), "b").commitNow();
        layout();
        leave(main);
        reopen(main); // from the background: the same screen does not count again
        Activity cart = new CartActivity();
        leave(main);
        open(cart);
        leave(cart);
        reopen(main);
        screens("/orders", "/order-detail", "/cart", "/order-detail");
    }

    @Test
    void whatOnlyMakesUpAScreenIsNotOne() throws Exception {
        assertTrue(FitaScreens.install());
        MainActivity main = new MainActivity();
        FragmentManager fm = main.getSupportFragmentManager();
        add(fm, new HeadlessFragment(), "headless");
        open(main);
        screens("/main");
        Fragment orders = new OrdersFragment();
        add(fm, orders, "orders");
        layout();
        add(orders.getChildFragmentManager(), new PlayerFragment(), "child");
        layout();
        add(fm, new CouponFragment(), "dialog");
        layout();
        Fragment hidden = new OrderDetailFragment();
        fm.beginTransaction().add(hidden, "hidden").hide(hidden).commitNow();
        layout();
        add(fm, new HostFragment(), "a host with nothing in it yet");
        layout();
        screens("/main", "/orders");
    }

    @Test
    void eachRecompositionFollowsTheSameControllerOnlyOnce() {
        assertTrue(FitaScreens.install());
        int[] listeners = new int[1];
        Nav nav = new Nav(new Composition()) {
            @Override
            public void addOnDestinationChangedListener(OnDestinationChangedListener listener) {
                listeners[0]++;
                super.addOnDestinationChangedListener(listener);
            }
        };
        for (int i = 0; i < 3; i++) FitaScreens.follow(nav);
        assertEquals(1, listeners[0]);
    }

    @Test
    void theOneBelowIsInFrontAgainWhenTheOneOnTopLeaves() throws Exception {
        assertTrue(FitaScreens.install());
        MainActivity main = new MainActivity();
        FragmentManager fm = main.getSupportFragmentManager();
        add(fm, new OrdersFragment(), "below");
        open(main);
        Fragment top = new OrderDetailFragment();
        add(fm, top, "top");
        layout();
        fm.beginTransaction().remove(top).commitNow();
        layout();
        fm.beginTransaction().remove(fm.findFragmentByTag("below")).commitNow();
        layout();
        screens("/orders", "/order-detail", "/orders"); // and nothing in place of the last one is no screen
    }

    // ----- Navigation in Fragments -----

    @Test
    void aFragmentOfNavigationGoesByTheRoutesTemplateOrByItsClass() throws Exception {
        assertTrue(FitaScreens.install());
        MainActivity main = new MainActivity();
        FragmentManager fm = main.getSupportFragmentManager();
        HostFragment host = new HostFragment();
        add(fm, host, "host");
        add(fm, new PlayerFragment(), "beside");
        graph(host.nav, "orders", "orders/{id}?tab={tab}", "dialog:coupon", null);
        Fragment orders = new OrdersFragment();
        add(host.getChildFragmentManager(), orders, "1");
        open(main);
        host.nav.navigate(2);
        Fragment detail = new Screen();
        host.getChildFragmentManager().beginTransaction().remove(orders).add(detail, "2").commitNow();
        layout();
        host.nav.navigate(3); // a dialog, over the screen
        leave(main);
        reopen(main);
        host.nav.navigate(4); // only an id
        host.getChildFragmentManager().beginTransaction().remove(detail).add(new OrderDetailFragment(), "4").commitNow();
        layout();
        screens("/orders", "/orders/{id}", "/order-detail");
    }

    @Test
    void aHostInsideAFragmentShowsTheScreen() throws Exception {
        assertTrue(FitaScreens.install());
        MainActivity main = new MainActivity();
        Fragment tabs = new Screen();
        add(main.getSupportFragmentManager(), tabs, "tabs");
        open(main);
        HostFragment host = new HostFragment();
        graph(host.nav, "feed");
        add(tabs.getChildFragmentManager(), host, "host");
        add(host.getChildFragmentManager(), new OrdersFragment(), "feed");
        layout();
        screens("/screen", "/feed");
    }

    // ----- how long a screen took: what begins one -----

    // what the core is told, by what it asks the window: with the traces off, or for what is no screen, nothing
    int asked(MainActivity main, Runnable what) {
        int before = main.content.asked;
        what.run();
        layout();
        return main.content.asked - before;
    }

    @Test
    void aFragmentThatComesAndAppearsBeginsAScreen() throws Exception {
        start(new FitaOptions(), 1.0);
        assertTrue(FitaScreens.install());
        MainActivity main = new MainActivity();
        FragmentManager fm = main.getSupportFragmentManager();
        Fragment orders = new OrdersFragment();
        add(fm, orders, "orders");
        open(main);
        assertEquals(1, asked(main, () -> add(fm, new OrderDetailFragment(), "detail")));
        assertEquals(0, asked(main, () -> add(fm, new HeadlessFragment(), "headless")));
        assertEquals(0, asked(main, () -> add(fm, new CouponFragment(), "dialog")));
        assertEquals(0, asked(main, () -> add(orders.getChildFragmentManager(), new PlayerFragment(), "a part of it")));
        // the page beside the one in front comes long before it appears
        Fragment page = new PlayerFragment();
        assertEquals(0, asked(main, () -> fm.beginTransaction().add(page, "page").setMaxLifecycle(page, Lifecycle.State.STARTED).commitNow()));
        assertEquals(0, asked(main, () -> fm.beginTransaction().setMaxLifecycle(page, Lifecycle.State.RESUMED).commitNow()));
        HostFragment host = new HostFragment();
        assertEquals(0, asked(main, () -> add(fm, host, "host")));
        assertEquals(1, asked(main, () -> add(host.getChildFragmentManager(), new OrdersFragment(), "in the host")));
    }

    @Test
    void aRouteOfComposeBeginsAScreen() throws Exception {
        start(new FitaOptions(), 1.0);
        assertTrue(FitaScreens.install());
        MainActivity main = new MainActivity();
        Nav nav = new Nav(new Composition());
        open(main);
        FitaScreens.follow(nav);
        graph(nav, "home", "orders", "dialog:coupon");
        assertEquals(1, asked(main, () -> nav.navigate(2)));
        assertEquals(0, asked(main, () -> nav.navigate(3)));
        screens("/main", "/home", "/orders");
    }

    // ----- a NavController of Compose -----

    static class Composition implements LifecycleOwner {
        final LifecycleRegistry registry = new LifecycleRegistry(this);

        @Override
        public Lifecycle getLifecycle() {
            return registry;
        }
    }

    @Test
    void theRoutesOfAFollowedControllerCountAndTheActivityDoesNot() throws Exception {
        assertTrue(FitaScreens.install());
        MainActivity main = new MainActivity();
        Composition composition = new Composition();
        Nav nav = new Nav(composition);
        // the first composition is inside the first layout, after the Activity appeared
        layouts.add(() -> {
            assertSame(nav, FitaScreens.follow(nav));
            assertSame(nav, FitaScreens.follow(nav));
            graph(nav, "home", "orders/{id}", "dialog:coupon", "com.shop.Orders.Detail/{id}");
            composition.registry.setCurrentState(Lifecycle.State.RESUMED);
        });
        open(main);
        nav.navigate(2);
        nav.navigate(2); // another order is the same screen
        nav.navigate(3);
        nav.popBackStack();
        nav.navigate(4);
        leave(main);
        composition.registry.setCurrentState(Lifecycle.State.CREATED);
        nav.navigate(1); // with the Activity behind, nobody saw it
        Activity cart = new CartActivity();
        open(cart);
        leave(cart);
        composition.registry.setCurrentState(Lifecycle.State.RESUMED);
        reopen(main);
        screens("/home", "/orders/{id}", "/orders/detail/{id}", "/cart", "/home");
    }

    @Test
    void aControllerWhosePlaceLeftNoLongerSaysTheScreen() throws Exception {
        assertTrue(FitaScreens.install());
        MainActivity main = new MainActivity();
        Composition composition = new Composition();
        Nav nav = new Nav(composition);
        open(main);
        FitaScreens.follow(nav);
        graph(nav, "home");
        composition.registry.setCurrentState(Lifecycle.State.RESUMED);
        composition.registry.setCurrentState(Lifecycle.State.DESTROYED);
        add(main.getSupportFragmentManager(), new OrdersFragment(), "orders");
        layout();
        screens("/main", "/home", "/orders");
    }

    // ----- the Activity -----

    @Test
    void anActivityWithNothingInsideStillCounts() throws Exception {
        assertTrue(FitaScreens.install());
        Activity cart = new CartActivity();
        open(cart);
        leave(cart);
        MainActivity main = new MainActivity();
        // one that only opens another leaves before its first layout
        fita.activities().onActivityCreated(main, null);
        fita.activities().onActivityStarted(main);
        fita.activities().onActivityResumed(main);
        fita.activities().onActivityPaused(main);
        layout();
        screens("/cart", "/main");
    }

    @Test
    void installedAfterTheActivityWasCreatedItStillFollowsIt() throws Exception {
        MainActivity main = new MainActivity();
        fita.activities().onActivityCreated(main, null);
        assertTrue(FitaScreens.install());
        reopen(main);
        add(main.getSupportFragmentManager(), new OrdersFragment(), "orders");
        layout();
        screens("/main", "/orders");
    }

    // ----- off -----

    @Test
    void withTheScreensOffOrTheSdkOffNothingCounts() throws Exception {
        FitaScreens.use(null);
        NavController nav = new Nav(new Composition());
        assertSame(nav, FitaScreens.follow(nav));
        assertNull(FitaScreens.follow(null));
        start(new FitaOptions().screens(false));
        assertFalse(FitaScreens.install());
        open(new MainActivity());
        screens();
        fita.off();
        assertFalse(FitaScreens.install());
    }

    @Test
    void whatBreaksInsideLeavesTheActivityAsTheScreen() throws Exception {
        assertTrue(FitaScreens.install());
        assertNull(FitaScreens.follow(null));
        Activity main = new BrokenActivity();
        fita.activities().onActivityCreated(main, null);
        fita.activities().onActivityStarted(main);
        fita.activities().onActivityResumed(main);
        layout();
        screens("/broken");
    }

    // ----- the names -----

    @Test
    void theRouteIsTheTemplateAndATypedOneIsTheNameOfItsClass() {
        List<String[]> cases = Arrays.asList(new String[][] {
            {"orders", "orders"}, {"orders/{id}", "orders/{id}"}, {"orders/{id}?tab={tab}&q={q}", "orders/{id}"},
            {"com.shop.Home", "home"}, {"com.shop.OrderDetail/{id}?tab={tab}", "order-detail/{id}"},
            {"com.shop.Orders.List", "orders/list"}, {"Home", "Home"}, {"Orders.List", "Orders.List"},
            {"v1.orders", "v1.orders"}, {"shop.Home.old", "shop.Home.old"}, {"a..B", "a..B"}, {"1.B", "1.B"},
            {"files/com.shop.Home", "files/com.shop.Home"}, {"", null}, {"?q={q}", null}, {null, null},
        });
        for (String[] c : cases) assertEquals(c[1], Routes.template(c[0]), String.valueOf(c[0]));
    }
}
