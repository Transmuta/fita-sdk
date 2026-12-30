package sh.fita.android.replay;

import android.annotation.SuppressLint;
import android.content.res.ColorStateList;
import android.graphics.Color;
import android.graphics.Matrix;
import android.graphics.Rect;
import android.graphics.RectF;
import android.graphics.drawable.ColorDrawable;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.os.Build;
import android.text.Layout;
import android.view.View;
import android.view.ViewGroup;
import android.view.Window;
import android.widget.AdapterView;
import android.widget.Checkable;
import android.widget.CompoundButton;
import android.widget.ImageView;
import android.widget.ProgressBar;
import android.widget.TextView;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;

/**
 * Reads the views of a window into a {@link Scene}, on the main thread: it looks at where each thing is and at nothing
 * else. What it does not know becomes one block, and what is typed, always the same one.
 */
@SuppressLint("NewApi") // FitaReplay turns nothing on before Android 8
final class Reader {
    /** In an {@code android:tag}: the app shows this piece. */
    static final String SHOW = "fita-show";
    /** Here or in a Compose {@code testTag}: this one is covered whole, also inside a piece it shows. */
    static final String COVER = "fita-cover";

    private static final int MAX_DEPTH = 100;
    private static final int MAX_LINES = 40;

    /** What the views above decide for the ones below. */
    private static final class Held {
        final Matrix matrix;
        final Area limit;
        final boolean isShown; // inside a piece the app shows
        final boolean mayShow; // nothing above draws over what it holds
        final int depth;
        final List<Area> covered = new ArrayList<>(1); // of the views next to each other, by a framework that lifts what is in one

        Held(Matrix matrix, Area limit, boolean isShown, boolean mayShow, int depth) {
            this.matrix = matrix;
            this.limit = limit;
            this.isShown = isShown;
            this.mayShow = mayShow;
            this.depth = depth;
        }
    }

    private final Kinds kinds = new Kinds();
    private final Map<View, Boolean> chosen;
    private final RectF corners = new RectF();
    private final int[] keyText = new int[1]; // how many texts are in the key being read
    private Area button; // where it is
    private int key = -1; // what the text of the key being read makes of it; -1 outside one
    private Scene scene;
    private FitaReplayBridge.Views views = FitaReplayBridge.views();

    /** {@code chosen}: the views the app said to show, or to cover. */
    Reader(Map<View, Boolean> chosen) {
        this.chosen = chosen;
    }

    /** {@code root}: of a window that is at {@code left} and {@code top} of the screen of {@code scene}. */
    void read(View root, int left, int top, Scene into) {
        scene = into;
        views = FitaReplayBridge.views();
        key = -1;
        Area window = into.windows.get(into.windows.size() - 1);
        Matrix m = new Matrix();
        m.setTranslate(left - root.getLeft(), top - root.getTop());
        view(root, new Held(m, window.in(into.screen), false, true, 0));
    }

    private Area area(Matrix m, float left, float top, float right, float bottom) {
        corners.set(left, top, right, bottom);
        m.mapRect(corners);
        return new Area((int) Math.floor(corners.left), (int) Math.floor(corners.top), (int) Math.ceil(corners.right), (int) Math.ceil(corners.bottom));
    }

    private Boolean choice(View v) {
        Object tag = v.getTag();
        if (COVER.equals(tag)) return false;
        Boolean said = views.choice(v);
        return said != null ? said : SHOW.equals(tag) ? Boolean.TRUE : chosen.get(v);
    }

    private static boolean isSeen(View v) {
        return v.getVisibility() == View.VISIBLE && v.getAlpha() > 0.02f && (Build.VERSION.SDK_INT < 29 || v.getTransitionAlpha() > 0.02f);
    }

    private void view(View v, Held held) {
        if (!isSeen(v) || held.depth > MAX_DEPTH || scene.isFull()) return;
        boolean shows = held.isShown;
        int kind = views.kind(v, shows);
        if (kind == FitaReplayBridge.Views.AWAY) {
            Window window = views.window(v);
            if (window != null) FitaReplay.follow(window);
            return;
        }
        Matrix m = held.matrix;
        Matrix moved = Build.VERSION.SDK_INT < 29 ? null : v.getAnimationMatrix(); // apart from its own
        if (v.getLeft() != 0 || v.getTop() != 0 || moved != null || !v.getMatrix().isIdentity()) {
            m = new Matrix(m);
            m.preTranslate(v.getLeft(), v.getTop());
            if (moved != null) m.preConcat(moved);
            m.preConcat(v.getMatrix());
        }
        Area whole = area(m, 0, 0, v.getWidth(), v.getHeight());
        Area seen = whole.in(held.limit);
        boolean clips = !(v.getParent() instanceof ViewGroup) || ((ViewGroup) v.getParent()).getClipChildren() || views.isClipping(v);
        if (seen.isEmpty() && (clips || !(v instanceof ViewGroup))) return;
        Area limit = clips ? seen : held.limit;
        Rect clip = v.getClipBounds();
        if (clip != null) limit = limit.in(area(m, clip.left, clip.top, clip.right, clip.bottom));

        for (Area each : held.covered) if (isMostlyIn(seen, each)) return;
        Boolean choice = choice(v);
        boolean compose = Compose.isHere(v); // it says that it is a field when something in it is
        if (kind == FitaReplayBridge.Views.PICKED || Kinds.isPicked(v) || (shows && v instanceof CompoundButton)) {
            scene.pick(seen);
            cover(v, seen, held);
            return;
        }
        if (v instanceof CompoundButton) scene.hush(seen); // a box and its text: in a list of them, the place is the answer
        if (Boolean.FALSE.equals(choice) || kind == FitaReplayBridge.Views.QUIET || (!compose && Kinds.isField(v)) || Kinds.isElsewhere(v)) {
            scene.add(Block.QUIET, seen, 0);
            if (Kinds.isElsewhere(v) || Boolean.FALSE.equals(choice)) scene.close(seen);
            cover(v, seen, held);
            return;
        }
        if (Boolean.TRUE.equals(choice) && !shows && held.mayShow && m.rectStaysRect()) {
            scene.add(Block.SHOWN, seen, 0);
            shows = true;
        }
        int before = key;
        int texts = keyText[0];
        Area around = button;
        boolean isKey = v.isClickable() && isKeySized(whole);
        if (isKey) {
            key = Keypads.Key.NONE;
            keyText[0] = 0;
            button = seen;
        }
        // the views inside a composition are in a group as large as it, which draws nothing and would be over all of it
        boolean ofCompose = v.getParent() instanceof View && Compose.isHere((View) v.getParent());
        if (!shows && !ofCompose) block(v, m, seen);
        if (!shows && kind == FitaReplayBridge.Views.TEXT) scene.add(Block.INK, Lines.block(whole.left, whole.top, whole.right, whole.bottom, -1, across(seen)), 0xff000000);
        if (v instanceof ViewGroup) children((ViewGroup) v, m, limit, shows, held);
        if (!shows && kind == FitaReplayBridge.Views.TAB) mark(v, held.matrix, held.limit);
        CharSequence said = v.getContentDescription();
        if (isKey) {
            if (keyText[0] == 0 && said != null) key = Keypads.label(said);
            scene.keys.add(new Keypads.Key(seen, key));
            key = before;
            keyText[0] = texts;
            button = around;
        }
    }

    /**
     * React Native may take what is in a view out of it, to the place right after it: what it covers is still what was in
     * it. The block is already over what comes before.
     */
    private void cover(View v, Area seen, Held held) {
        if (views.isPlain(v.getClass())) held.covered.add(seen);
    }

    private static boolean isMostlyIn(Area a, Area cover) {
        Area both = a.in(cover);
        return !both.isEmpty() && 2L * both.width() * both.height() >= (long) a.width() * a.height();
    }

    private boolean isKeySized(Area a) {
        return a.width() * 2 <= scene.screen.width() && a.height() <= scene.pixels(140);
    }

    private void children(ViewGroup group, Matrix m, Area limit, boolean shows, Held held) {
        Matrix inside = m;
        if (group.getScrollX() != 0 || group.getScrollY() != 0) {
            inside = new Matrix(m);
            inside.preTranslate(-group.getScrollX(), -group.getScrollY());
        }
        boolean compose = Compose.isHere(group);
        if (compose) Compose.read(group, m, limit, shows, scene);
        boolean mayShow = held.mayShow && !compose && !kinds.isDrawingOver(group) && !hasOver(group) && !Lists.isDrawnOver(group);
        Held next = new Held(inside, limit, shows, mayShow, held.depth + 1);
        int count = group.getChildCount();
        View[] order = ordered(group, count);
        View tab = tab(group, count);
        Class<?> picked = tab == null ? picked(group, count) : null;
        for (View v : order) {
            if (v == null) continue;
            if (v.getClass() == picked && isSeen(v)) scene.pick(area(inside, v.getLeft(), v.getTop(), v.getRight(), v.getBottom()).in(limit));
            else view(v, next);
        }
        if (tab != null && !shows) mark(tab, inside, limit);
    }

    /** With one of a group chosen, the ones like it all look the same: which one is what the user answered. */
    private Class<?> picked(ViewGroup group, int count) {
        if (group.isSelected() || group.isActivated()) return null; // all of it is, and not one of it
        for (int i = 0; i < count; i++) {
            View v = group.getChildAt(i);
            if (v == null || !(v.isClickable() || group instanceof AdapterView)) continue;
            if (v.isSelected() || v.isActivated() || (v instanceof Checkable && ((Checkable) v).isChecked())) {
                // a plain class is the one of everything around it, and the framework says which ones are alike
                return v instanceof CompoundButton || views.isPlain(v.getClass()) ? null : v.getClass();
            }
        }
        return null;
    }

    // something of the app's, over the children: a wave when touched is of no harm
    private static boolean hasOver(View v) {
        Drawable over = v.getForeground();
        return over != null && !(over instanceof RippleDrawable);
    }

    // from back to front: the ones that are raised come last
    private static View[] ordered(ViewGroup group, int count) {
        View[] out = new View[count];
        for (int i = 0; i < count; i++) {
            View v = group.getChildAt(i);
            int at = i;
            if (v != null) for (; at > 0 && out[at - 1] != null && out[at - 1].getZ() > v.getZ(); at--) out[at] = out[at - 1];
            out[at] = v;
        }
        return out;
    }

    /** What a view shows by itself, without its children. */
    private void block(View v, Matrix m, Area seen) {
        // over a piece that shows, it is covered to its edges
        if (scene.isOverShown(seen) && (!(v instanceof ViewGroup) || kinds.isDrawing(v))) scene.add(Block.UNKNOWN, seen, 0);
        if (isBackdrop(v, seen)) {
            scene.add(Block.SHADE, seen, views.background(v));
        } else if (v.getBackground() != null && !Kinds.isWave(v.getBackground()) && !isNothing(v.getBackground())) {
            scene.add(Block.BACKGROUND, seen, colour(v.getBackground()));
        }
        if (v instanceof TextView) {
            text((TextView) v, m, seen);
        } else if (v instanceof ImageView) {
            if (((ImageView) v).getDrawable() != null) image(seen);
        } else if (v instanceof ProgressBar) {
            // how far it is may be of the user's
            int line = Math.min(seen.height(), scene.pixels(6));
            int middle = (seen.top + seen.bottom) / 2;
            scene.add(Block.QUIET, new Area(seen.left, middle - line / 2, seen.right, middle + line - line / 2), 0);
        } else if (v instanceof ViewGroup) {
            if (kinds.isDrawing(v)) scene.add(Block.BACKGROUND, seen, 0);
        } else if (v.getClass() != View.class && kinds.isDrawing(v)) {
            scene.add(Block.UNKNOWN, seen, 0);
            scene.close(seen);
        }
    }

    /** A transparent colour: the window of a dialog that brings its own background, for one. */
    private static boolean isNothing(Drawable background) {
        return background instanceof ColorDrawable && Color.alpha(((ColorDrawable) background).getColor()) == 0;
    }

    /** The shade behind a dialog that the app draws: most of the window, with what is behind it seen through. */
    private boolean isBackdrop(View v, Area seen) {
        Area window = scene.windows.get(scene.windows.size() - 1);
        if (2L * seen.width() * seen.height() < (long) window.width() * window.height()) return false;
        Integer colour = views.background(v);
        return colour != null && Color.alpha(colour) > 0 && Color.alpha(colour) < 255;
    }

    private void image(Area seen) {
        boolean icon = seen.width() <= scene.pixels(48) && seen.height() <= scene.pixels(48);
        int side = Math.min(seen.width(), seen.height());
        scene.add(icon ? Block.INK : Block.IMAGE, icon ? seen.wider(-side / 5) : seen, 0);
    }

    /** With no window to look at, the background may say its own colour. */
    private static int colour(Drawable background) {
        if (background instanceof ColorDrawable) return ((ColorDrawable) background).getColor();
        ColorStateList fill = background instanceof GradientDrawable ? ((GradientDrawable) background).getColor() : null;
        return fill == null ? 0 : fill.getDefaultColor();
    }

    @SuppressLint("RtlHardcoded")
    private void text(TextView v, Matrix m, Area seen) {
        int colour = v.getCurrentTextColor() | 0xff000000;
        if (v instanceof CompoundButton) {
            colour = v.getTextColors().getDefaultColor() | 0xff000000;
            // chosen or not is what the user answered: the box is always the same
            int side = Math.min(scene.pixels(18), Math.min(seen.height(), seen.width()));
            int middle = (seen.top + seen.bottom) / 2;
            int from = v.getText().length() > 0 && !(v.getCompoundPaddingLeft() > v.getCompoundPaddingRight()) ? seen.right - side : seen.left;
            scene.add(Block.QUIET, new Area(from, middle - side / 2, from + side, middle + side - side / 2), 0);
        }
        Layout layout = v.getLayout();
        CharSequence text = v.getText();
        if (layout == null || text.length() == 0) return;
        int label = Keypads.label(text);
        if (key >= 0) {
            key = keyText[0]++ == 0 ? label : Keypads.Key.MORE;
        } else if (label == Keypads.Key.ONE) {
            scene.keys.add(new Keypads.Key(seen, label)); // the app may see the touch somewhere else
        }
        int left = v.getCompoundPaddingLeft() - v.getScrollX();
        int top = v.getExtendedPaddingTop() - v.getScrollY() + offset(v, layout);
        for (int i = 0, lines = Math.min(layout.getLineCount(), MAX_LINES); i < lines; i++) {
            float from = layout.getLineLeft(i);
            float to = layout.getLineRight(i);
            if (to <= from) continue;
            int align = layout.getParagraphAlignment(i) == Layout.Alignment.ALIGN_CENTER ? 0 : from > layout.getWidth() - to + 1 ? 1 : -1;
            Area line = area(m, left + from, top + layout.getLineTop(i), left + to, top + layout.getLineBottom(i));
            if (line.in(seen).isEmpty()) continue;
            scene.add(Block.INK, Lines.block(line.left, line.top, line.right, line.bottom, align, across(seen)), colour);
        }
    }

    /**
     * From side to side of the button it is in, or of the window: a view as wide as its text would cut the bar where the
     * text ends.
     */
    private Area across(Area seen) {
        Area window = key >= 0 ? button : scene.windows.get(scene.windows.size() - 1).in(scene.screen);
        return new Area(window.left, seen.top, window.right, seen.bottom);
    }

    // where the text begins in a box taller than it
    private static int offset(TextView v, Layout layout) {
        int room = v.getHeight() - v.getExtendedPaddingTop() - v.getExtendedPaddingBottom() - layout.getHeight();
        int gravity = v.getGravity() & android.view.Gravity.VERTICAL_GRAVITY_MASK;
        if (room <= 0 || gravity == android.view.Gravity.TOP) return 0;
        return gravity == android.view.Gravity.BOTTOM ? room : room / 2;
    }

    /**
     * The selected one of a group of tabs. Only what says that it is one counts: two options side by side, also at the
     * bottom of the screen, look the same as tabs, and which one is selected is what the user answered.
     */
    private static View tab(ViewGroup group, int count) {
        for (int i = 0; i < count; i++) {
            View v = group.getChildAt(i);
            if (v != null && v.isSelected() && v.isClickable()) return Kinds.isTab(group, v) ? v : null;
        }
        return null;
    }

    private void mark(View selected, Matrix m, Area limit) {
        Area tab = area(m, selected.getLeft(), selected.getTop(), selected.getRight(), selected.getBottom()).in(limit);
        scene.add(Block.MARK, new Area(tab.left, tab.bottom - scene.pixels(4), tab.right, tab.bottom), 0);
    }
}
