package sh.fita.android;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static sh.fita.android.ClientTest.KEY;

import android.app.Activity;
import android.app.Application;
import android.view.View;
import android.view.ViewGroup;
import android.view.ViewTreeObserver;
import android.view.Window;
import java.io.File;
import java.lang.reflect.Constructor;
import java.util.ArrayList;
import java.util.List;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

/**
 * Who follows the app from before {@code Fita.init}, and what the drawing asks of the window. The Android classes here are
 * the shell in {@code android.jar}, where every clock is at zero: the times are in {@link StartsTest} and {@link
 * DrawingTest}, and the real ones, in the test on the device ({@code e2e/android.sh}).
 */
class OpeningTest {
    @TempDir File tmp;

    /** A view that is on the screen, and counts what is asked of it. */
    static class Screen extends ViewGroup {
        final ViewTreeObserver tree = tree();
        boolean laidOut = true;
        int children = 1;
        int redraws;

        Screen() {
            super(null);
        }

        private static ViewTreeObserver tree() {
            try {
                Constructor<?> any = ViewTreeObserver.class.getDeclaredConstructors()[0];
                any.setAccessible(true);
                return (ViewTreeObserver) any.newInstance(new Object[any.getParameterCount()]);
            } catch (ReflectiveOperationException e) {
                throw new AssertionError(e);
            }
        }

        @Override
        public ViewTreeObserver getViewTreeObserver() {
            return tree;
        }

        @Override
        public boolean isLaidOut() {
            return laidOut;
        }

        @Override
        public int getChildCount() {
            return children;
        }

        @Override
        public void postInvalidateOnAnimation() {
            redraws++;
        }

        @Override
        protected void onLayout(boolean changed, int l, int t, int r, int b) {}
    }

    static class CheckoutActivity extends Activity {
        final Screen content = new Screen();

        @Override
        public <T extends View> T findViewById(int id) {
            @SuppressWarnings("unchecked")
            T found = (T) content;
            return found;
        }
    }

    @AfterEach
    void stop() {
        FitaStartProvider.stop();
        Fita.close(0);
        Fita.swap(null);
    }

    @Test
    void anEmptyWindowIsNotContentAndTheDrawingOfComposeMayBeTheSecond() {
        CheckoutActivity a = new CheckoutActivity();
        FirstDraw second = new FirstDraw(a.content, 2, now -> {});
        a.content.children = 0;
        assertTrue(second.onPreDraw());
        assertEquals(0, a.content.redraws, "nothing of the app's yet");
        a.content.children = 1;
        assertTrue(second.onPreDraw());
        assertEquals(1, a.content.redraws, "there may be nothing else to draw");
        assertTrue(second.onPreDraw());
        assertEquals(1, a.content.redraws);
        assertTrue(new FirstDraw(null, 1, now -> {}).onPreDraw(), "an error never holds the drawing");
        assertTrue(FirstDraw.isLaidOut(a));
        assertFalse(FirstDraw.isLaidOut(new Activity()), "with nothing in it");
        FirstDraw.watch(new Activity(), 1, now -> {});
    }

    @Test
    void theAppIsFollowedFromBeforeInitUntilNobodyWantsTheStarts() {
        AppTest.FakeApp app = new AppTest.FakeApp(tmp);
        List<Runnable> next = new ArrayList<>();
        assertTrue(new FitaStartProvider().onCreate(), "without a context, nothing is measured");
        new FitaStartProvider().watch(app, next::add);
        assertEquals(1, app.watching.size());
        next.get(0).run();
        play(app.watching.get(0));
        Fita.init(app, options());
        assertEquals(2, app.watching.size());
        Fita.close(0);
        assertEquals(1, app.watching.size(), "the next init may want them");
        Fita.swap(null);
        Fita.init(app, options().traces(false));
        assertEquals(1, app.watching.size(), "only the screens and the front");
    }

    @Test
    void aStartGoesToWhoeverIsListening() {
        AppTest.FakeApp app = new AppTest.FakeApp(tmp);
        new FitaStartProvider().watch(app, Runnable::run);
        FitaStartProvider.Activities all = (FitaStartProvider.Activities) app.watching.get(0);
        List<String> got = new ArrayList<>();
        // before API 24 (0 here) nobody knows when the process was born: the first one is not measured
        all.starts.created(0);
        all.starts.drawn(5);
        FitaStartProvider.listen((cold, from, to) -> got.add(cold + " " + from + "-" + to));
        all.starts.destroyed(10, false);
        all.starts.created(20);
        all.starts.drawn(50);
        FitaStartProvider.listen(null);
        all.starts.destroyed(60, false);
        all.starts.created(70);
        all.starts.drawn(80);
        assertEquals(List.of("false 20-50"), got);
        assertFalse(FitaStartProvider.startedForSomethingElse(app), "before Android 15, the system does not say");
    }

    static void play(Application.ActivityLifecycleCallbacks android) {
        Activity a = new CheckoutActivity();
        android.onActivityPreCreated(a, null);
        android.onActivityCreated(a, null);
        android.onActivityStarted(a);
        android.onActivityResumed(a);
        android.onActivityResumed(new Activity() {
            @Override
            public <T extends View> T findViewById(int id) {
                throw new IllegalStateException("broken");
            }
        });
        android.onActivityPaused(a);
        android.onActivitySaveInstanceState(a, null);
        android.onActivityStopped(a);
        android.onActivityDestroyed(a);
    }

    @Test
    void itProvidesNothing() {
        FitaStartProvider p = new FitaStartProvider();
        assertNull(p.query(null, null, null, null, null));
        assertNull(p.getType(null));
        assertNull(p.insert(null, null));
        assertEquals(0, p.delete(null, null, null) + p.update(null, null, null, null));
    }

    FitaOptions options() {
        return new FitaOptions().key(KEY).host("http://127.0.0.1:9").captureUncaught(false).anr(false);
    }

    /** The screens of the app, as {@link Hooks} tells them: what begins, and what does not. */
    @Test
    void anotherActivityOnTopBeginsAScreenAndNothingElseDoes() {
        AppTest.FakeApp app = new AppTest.FakeApp(tmp);
        Fita.init(app, options());
        Application.ActivityLifecycleCallbacks android = app.watching.get(0);
        Tracing tracing = Fita.current().tracing();
        CheckoutActivity first = new CheckoutActivity();
        open(android, first);
        assertNull(tracing.drawing.watch(), "the first one is the app's start");
        Activity second = new AppTest.OrderDetailActivity();
        android.onActivityPaused(first);
        android.onActivityPreCreated(second, null);
        android.onActivityCreated(second, null);
        assertNotNull(tracing.drawing.watch());
        android.onActivityStarted(second);
        android.onActivityResumed(second);
        android.onActivityStopped(first);
        android.onActivityPaused(second);
        android.onActivityStarted(first);
        android.onActivityResumed(first);
        assertNull(tracing.drawing.watch(), "back to one that was there");
        // turned to its side
        Activity turned = new Activity() {
            @Override
            public boolean isChangingConfigurations() {
                return true;
            }
        };
        android.onActivityStarted(turned);
        android.onActivityDestroyed(turned);
        android.onActivityCreated(new CheckoutActivity(), null);
        assertNull(tracing.drawing.watch(), "the same one, recreated");
        // with the app behind, another one is a way to open it, and not a screen
        for (int i = 0; i < 4; i++) android.onActivityStopped(first);
        android.onActivityCreated(new CheckoutActivity(), null);
        assertNull(tracing.drawing.watch());
        // what is inside one that did not appear yet is part of it
        first.content.laidOut = false;
        FitaBridge.screenBegan(first, 5, 1);
        first.content.laidOut = true;
        assertNull(tracing.drawing.watch());
        FitaBridge.screenBegan(first, 5, 1);
        FitaBridge.screen("inside");
        assertNull(tracing.drawing.watch(), "somebody already waits for its drawing");
        Fita.close(0);
        FitaBridge.screenBegan(first, 5, 1);
        FitaBridge.screen("after");
    }

    @Test
    void initInsideTheFirstActivityStillSeesTheNextOne() {
        AppTest.FakeApp app = new AppTest.FakeApp(tmp);
        Fita.init(app, options()); // in its onCreate: Android already told of its creation
        Application.ActivityLifecycleCallbacks android = app.watching.get(0);
        CheckoutActivity first = new CheckoutActivity();
        android.onActivityStarted(first);
        android.onActivityResumed(first);
        android.onActivityCreated(new AppTest.OrderDetailActivity(), null);
        assertNotNull(Fita.current().tracing().drawing.watch());
    }

    static void open(Application.ActivityLifecycleCallbacks android, Activity a) {
        android.onActivityCreated(a, null);
        android.onActivityStarted(a);
        android.onActivityResumed(a);
    }
}
