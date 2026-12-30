package sh.fita.reactnative.replay;

import android.app.Dialog;
import android.graphics.Color;
import android.view.View;
import android.view.ViewGroup;
import android.view.Window;
import com.facebook.react.R;
import com.facebook.react.ReactRootView;
import com.facebook.react.bridge.ReadableMap;
import com.facebook.react.uimanager.BackgroundStyleApplicator;
import com.facebook.react.uimanager.ReactOverflowView;
import com.facebook.react.uimanager.style.LogicalEdge;
import com.facebook.react.views.image.ReactImageView;
import com.facebook.react.views.modal.ReactModalHostView;
import com.facebook.react.views.scroll.ReactHorizontalScrollView;
import com.facebook.react.views.scroll.ReactScrollView;
import com.facebook.react.views.swiperefresh.ReactSwipeRefreshLayout;
import com.facebook.react.views.view.ReactViewGroup;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashSet;
import java.util.List;
import java.util.Set;
import sh.fita.android.replay.FitaReplayBridge;

/**
 * React Native's views, for the session recording. Almost everything in a screen is a {@code ReactViewGroup}: what it is
 * comes from the accessibility props, and, in an app without them, from how the views next to it look.
 */
final class ReactViews extends FitaReplayBridge.Views {
    static final String SHOW = "fita-show";
    static final String COVER = "fita-cover";

    /** What these have is always an answer, by the names both {@code role} and {@code accessibilityRole} use. */
    private static final Set<String> ANSWERS = new HashSet<>(Arrays.asList(
            "CHECKBOX", "RADIO", "SWITCH", "TOGGLEBUTTON", "COMBOBOX", "DROPDOWNLIST", "SPINBUTTON", "ADJUSTABLE", "SLIDER", "OPTION", "PROGRESSBAR", "METER"));
    private static final String PREPARED_TEXT = "com.facebook.react.views.text.PreparedLayoutTextView";
    private static final String NESTED_SCROLL = "com.facebook.react.views.scroll.ReactNestedScrollView";
    /** react-native-screens draws the screens one over the other, and nothing of its own. */
    private static final String SCREENS = "com.swmansion.rnscreens.";

    private static final int MAX_ALIKE = 40;
    private static final int MAX_WRAPS = 3;
    /** Up to this many dp, a box inside something to press is a mark: of a radio, of a check box. */
    private static final int MARK_DP = 32;

    @Override
    public boolean isPlain(Class<?> type) {
        if (type == ReactViewGroup.class || type == ReactScrollView.class || type == ReactHorizontalScrollView.class
                || type == ReactSwipeRefreshLayout.class || type == ReactRootView.class) return true;
        String name = type.getName();
        return name.equals(PREPARED_TEXT) || name.equals(NESTED_SCROLL) || name.startsWith(SCREENS);
    }

    @Override
    public Boolean choice(View view) {
        Object test = view.getTag(R.id.react_test_id);
        Object id = view.getTag(R.id.view_tag_native_id);
        if (COVER.equals(test) || COVER.equals(id)) return false;
        // React Native takes what is in a view with only a testID out of it: there, nothing says what the app chose
        return SHOW.equals(id) ? Boolean.TRUE : null;
    }

    @Override
    public boolean isClipping(View view) {
        if (!(view instanceof ReactOverflowView)) return false;
        String overflow = ((ReactOverflowView) view).getOverflow();
        return "hidden".equals(overflow) || "scroll".equals(overflow);
    }

    @Override
    public Integer background(View view) {
        return view instanceof ReactViewGroup ? BackgroundStyleApplicator.getBackgroundColor(view) : null;
    }

    @Override
    public Window window(View view) {
        Dialog dialog = ((ReactModalHostView) view).getDialog();
        return dialog == null ? null : dialog.getWindow();
    }

    @Override
    public int kind(View view, boolean shows) {
        // what it holds says it is here, and is in the window of the Modal, which is read apart
        if (view instanceof ReactModalHostView) return AWAY;
        if (view.getClass().getName().equals(PREPARED_TEXT)) return isAnswer(view) ? PICKED : TEXT;
        if (isAnswer(view)) return PICKED;
        boolean isTab = isRole(view, "TAB") && isRow(view);
        if (says(view, "selected")) {
            if (!isTab) return PICKED;
            return view.isSelected() ? TAB : USUAL;
        }
        if (shows || isTab || !(view instanceof ReactViewGroup || view instanceof ReactImageView)) return USUAL;
        if (view.isClickable()) return isOddOneThere(view) ? PICKED : USUAL;
        return isMark(view) ? QUIET : USUAL;
    }

    // ----- what the app says of it -----

    private static boolean isAnswer(View view) {
        return says(view, "checked") || ANSWERS.contains(role(view, R.id.role)) || ANSWERS.contains(role(view, R.id.accessibility_role));
    }

    private static boolean isRole(View view, String name) {
        return name.equals(role(view, R.id.role)) || name.equals(role(view, R.id.accessibility_role));
    }

    private static String role(View view, int id) {
        Object role = view.getTag(id);
        return role instanceof Enum ? ((Enum<?>) role).name() : "";
    }

    /** Is it in {@code accessibilityState}? Also when it is {@code false}: the ones not chosen say so too. */
    private static boolean says(View view, String state) {
        Object all = view.getTag(R.id.accessibility_state);
        return all instanceof ReadableMap && ((ReadableMap) all).hasKey(state) && !((ReadableMap) all).isNull(state);
    }

    // ----- what the ones next to it look like -----

    /** The view that stands for {@code view} among others: the outermost one that holds only it. */
    private static View outermost(View view) {
        View out = view;
        for (int i = 0; i < MAX_WRAPS && out.getParent() instanceof ReactViewGroup; i++) {
            if (((ViewGroup) out.getParent()).getChildCount() != 1) break;
            out = (View) out.getParent();
        }
        return out;
    }

    /** What can be pressed in {@code place}, when it holds only that. A field, which is clickable too, is not that. */
    private static View pressable(View place) {
        View v = place;
        for (int i = 0; i <= MAX_WRAPS && v != null; i++) {
            if (v.isClickable()) return v instanceof ReactViewGroup ? v : null;
            if (!(v instanceof ViewGroup) || ((ViewGroup) v).getChildCount() != 1) return null;
            v = ((ViewGroup) v).getChildAt(0);
        }
        return null;
    }

    /**
     * Do the ones like it, next to it, not all look the same? Then the colours may say which one was chosen. Two buttons
     * of different colours are also covered: nothing tells them from two answers. React Native puts what is in several
     * views in only one, so the others count while each one is close to the next.
     */
    private static boolean isOddOneThere(View view) {
        View place = outermost(view);
        if (!(place.getParent() instanceof ViewGroup)) return false;
        ViewGroup group = (ViewGroup) place.getParent();
        List<View> places = new ArrayList<>();
        List<Long> looks = new ArrayList<>();
        long mine = look(view);
        boolean isAnyOther = false;
        for (int i = 0, n = group.getChildCount(); i < n && places.size() < MAX_ALIKE; i++) {
            View other = pressable(group.getChildAt(i));
            if (other == null || other == view || other.getVisibility() != View.VISIBLE || isRole(other, "TAB") || Math.abs(other.getHeight() - view.getHeight()) * 6 > view.getHeight()) continue;
            places.add(group.getChildAt(i));
            looks.add(look(other));
            isAnyOther |= looks.get(looks.size() - 1).longValue() != mine;
        }
        if (!isAnyOther) return false;
        List<View> near = new ArrayList<>();
        near.add(place);
        for (int i = 0; i < near.size(); i++) {
            for (int k = places.size() - 1; k >= 0; k--) {
                if (!isNear(near.get(i), places.get(k), view.getHeight())) continue;
                if (looks.get(k).longValue() != mine) return true;
                near.add(places.remove(k));
                looks.remove(k);
            }
        }
        return false;
    }

    private static boolean isNear(View a, View b, int gap) {
        return a.getLeft() - gap <= b.getRight() && b.getLeft() - gap <= a.getRight() && a.getTop() - gap <= b.getBottom() && b.getTop() - gap <= a.getBottom();
    }

    /** Its colours, and the ones of what fills it. */
    private static long look(View view) {
        long look = view.isSelected() ? 1 : 0; // an app may say it only of the chosen one
        View v = view;
        for (int i = 0; i <= MAX_WRAPS && v != null; i++) {
            look = ((look * 31 + fill(v)) * 31 + border(v)) * 31 + Math.round(v.getAlpha() * 20);
            v = v instanceof ReactViewGroup && ((ViewGroup) v).getChildCount() == 1 ? ((ViewGroup) v).getChildAt(0) : null;
        }
        return look;
    }

    private static int fill(View view) {
        Integer colour = BackgroundStyleApplicator.getBackgroundColor(view);
        return colour == null || Color.alpha(colour) == 0 ? 0 : colour;
    }

    private static long border(View view) {
        long out = 0;
        for (LogicalEdge edge : new LogicalEdge[] {LogicalEdge.ALL, LogicalEdge.BOTTOM}) {
            Float width = BackgroundStyleApplicator.getBorderWidth(view, edge);
            Integer colour = BackgroundStyleApplicator.getBorderColor(view, edge);
            out = (out * 31 + (width == null ? 0 : Math.round(width * 4))) * 31 + (colour == null ? 0 : colour);
        }
        return out;
    }

    /** A small box with a look of its own, inside something to press: whether it is filled is the answer. */
    private static boolean isMark(View view) {
        float most = MARK_DP * view.getResources().getDisplayMetrics().density;
        if (view.getWidth() > most || view.getHeight() > most || view.getWidth() == 0) return false;
        if (!(view instanceof ReactImageView) && view.getBackground() == null) return false;
        View v = view;
        for (int i = 0; i <= MAX_WRAPS && v.getParent() instanceof ReactViewGroup; i++) {
            v = (View) v.getParent();
            if (v.isClickable()) return true;
        }
        return false;
    }

    /** Is it in a row that goes from side to side of the screen? */
    private static boolean isRow(View view) {
        View place = outermost(view);
        if (!(place.getParent() instanceof ViewGroup)) return false;
        ViewGroup group = (ViewGroup) place.getParent();
        int n = 0;
        int width = 0;
        for (int i = 0; i < group.getChildCount(); i++) {
            View other = pressable(group.getChildAt(i));
            if (other == null || group.getChildAt(i).getTop() != place.getTop()) continue;
            n++;
            width += group.getChildAt(i).getWidth();
        }
        return n >= 2 && n <= 7 && width * 10 >= view.getRootView().getWidth() * 8 && view.getHeight() <= 100 * view.getResources().getDisplayMetrics().density;
    }
}
