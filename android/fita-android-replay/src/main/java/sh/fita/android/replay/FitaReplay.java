package sh.fita.android.replay;

import android.app.Activity;
import android.app.Application;
import android.content.Context;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import android.view.View;
import android.view.ViewConfiguration;
import android.view.Window;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Map;
import java.util.WeakHashMap;
import sh.fita.android.FitaBridge;

/**
 * The session recording: pictures of the app's screens made only of flat blocks, with where the user touched, which
 * screens they went through and when an error happened.
 *
 * <pre>{@code
 * Fita.init(this, "fita_br_pub_…");
 * FitaReplay.install(this);
 * }</pre>
 *
 * <p>No text, no image and nothing typed is ever in a picture: the SDK draws the blocks by where each thing is, and only
 * looks at the screen for their colours. The app may show a piece of a screen ({@link #show}); a field for typing never
 * shows. Whether it records, and how much, is chosen in Fita, where it starts off.
 */
public final class FitaReplay {
    private static final String TAG = "fita";
    private static final Map<View, Boolean> CHOSEN = new WeakHashMap<>(); // only on the main thread
    private static final List<String> IGNORED = new ArrayList<>();
    private static Session current;
    private static boolean off;

    private FitaReplay() {}

    /**
     * Turns it on. Call it after {@code Fita.init}, in {@code Application.onCreate}; later than that, with the
     * {@code Activity} in front. {@code true} if it did; it never throws into the app. It needs Android 8.
     */
    public static synchronized boolean install(Context context) {
        try {
            if (off || current != null) return current != null;
            if (Build.VERSION.SDK_INT < 26) return false;
            Session next = new Session((Application) context.getApplicationContext());
            FitaBridge.ReplayLink link = FitaBridge.onReplay(next);
            if (link == null) {
                Log.w(TAG, "FitaReplay.install did nothing: call it after Fita.init, and not in development.");
                return false;
            }
            next.start(link, IGNORED);
            current = next;
            if (context instanceof Activity) onMain(() -> next.show((Activity) context));
            return true;
        } catch (Throwable e) {
            quietly("the session recording did not turn on, the app carries on: ", e);
            return false;
        }
    }

    /** Nothing is recorded from here on, whatever Fita says, until the app opens again. */
    public static synchronized void off() {
        off = true;
        Session s = current;
        current = null;
        if (s != null) s.closed();
    }

    /**
     * Screens never to record, besides the ones chosen in Fita, by their names there ({@code /checkout}, {@code
     * /account/*}). Call it before {@link #install}.
     */
    public static synchronized void ignoreScreens(String... names) {
        if (names != null) IGNORED.addAll(Arrays.asList(names));
    }

    /**
     * Shows this piece of the screen as it is, with what is in it: only for what is the same for every user. The fields
     * in it, a web page and a video stay covered. In a layout, it is {@code android:tag="fita-show"}. Compose
     * is shown by the whole {@code ComposeView}, and not by a piece of it: the SDK cannot see what may be drawn over one.
     */
    public static void show(View view) {
        choose(view, true);
    }

    /**
     * Covers this piece whole, with not even its blocks: also inside one that shows. In a layout, {@code
     * android:tag="fita-cover"}; in Compose, {@code Modifier.testTag("fita-cover")}.
     */
    public static void cover(View view) {
        choose(view, false);
    }

    private static void choose(View view, boolean shows) {
        if (view != null) onMain(() -> CHOSEN.put(view, shows));
    }

    /** Also takes where the user touches in this window, of a dialog: Android only tells the SDK of each {@code Activity}'s. */
    public static void follow(Window window) {
        Session s = session();
        if (s != null && window != null) onMain(() -> s.follow(window));
    }

    /** The SDK was turned off: a new {@code Fita.init} may bring the recording back. */
    static synchronized void ended(Session s) {
        if (current == s) current = null;
    }

    private static synchronized Session session() {
        return current;
    }

    static void onMain(Runnable what) {
        Runnable safe = () -> {
            try {
                what.run();
            } catch (Throwable e) {
                quietly("the session recording failed, the app carries on: ", e);
            }
        };
        if (Looper.myLooper() == Looper.getMainLooper()) safe.run();
        else new Handler(Looper.getMainLooper()).post(safe);
    }

    static void quietly(String what, Throwable e) {
        try {
            Log.w(TAG, what + e);
        } catch (Throwable ignored) {
            // not even the warning takes the app down
        }
    }

    static Map<View, Boolean> chosen() {
        return CHOSEN;
    }

    static float slop(Context app) {
        return ViewConfiguration.get(app).getScaledTouchSlop();
    }
}
