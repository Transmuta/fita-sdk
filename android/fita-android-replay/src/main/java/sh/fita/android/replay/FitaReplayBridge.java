package sh.fita.android.replay;

import android.view.View;
import android.view.Window;

/**
 * For the Fita packages of frameworks with views of their own (React Native): what each of these views is, as far as
 * covering it goes. Everything else about the recording stays the same. It is not for the app.
 */
public final class FitaReplayBridge {
    private static volatile Views views = new Views();

    private FitaReplayBridge() {}

    /** Asks {@code next} about each view, from now on. */
    public static void use(Views next) {
        if (next != null) views = next;
    }

    static Views views() {
        return views;
    }

    /** What the framework knows of its views. Called on the main thread, for each view of each picture. */
    public static class Views {
        /** Like any other view of Android's. */
        public static final int USUAL = 0;
        /** Something to pick, or typed: always the same grey, and a touch on it is not told. */
        public static final int PICKED = 1;
        /** The same grey, for what is in it. */
        public static final int QUIET = 2;
        /** It writes a text by itself: one bar. */
        public static final int TEXT = 3;
        /** The one selected of a row of tabs, when the app says that they are tabs. */
        public static final int TAB = 4;
        /** It is in the tree, and what it holds is in another window ({@link #window}). */
        public static final int AWAY = 5;

        /** One of the above. {@code shows}: it is in a piece the app chose to show. */
        public int kind(View view, boolean shows) {
            return USUAL;
        }

        /** Did the app say to show it ({@code true}), or to cover it ({@code false})? {@code null}: neither. */
        public Boolean choice(View view) {
            return null;
        }

        /** Is what goes past its edges cut, whatever Android's {@code clipChildren} says? */
        public boolean isClipping(View view) {
            return false;
        }

        /** Does this class of the framework's draw nothing over what it holds, and only a background under it? */
        public boolean isPlain(Class<?> type) {
            return false;
        }

        /** The colour of its background, with how much it lets through; {@code null}: Android's own says it. */
        public Integer background(View view) {
            return null;
        }

        /** Of a view that is {@link #AWAY}, for the touches in it. */
        public Window window(View view) {
            return null;
        }
    }
}
