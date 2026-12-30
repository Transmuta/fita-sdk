package sh.fita.android.replay;

import android.graphics.Canvas;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.RippleDrawable;
import android.text.method.PasswordTransformationMethod;
import android.view.SurfaceView;
import android.view.TextureView;
import android.view.View;
import android.view.ViewGroup;
import android.view.accessibility.AccessibilityNodeInfo;
import android.webkit.WebView;
import android.widget.CalendarView;
import android.widget.Checkable;
import android.widget.CheckedTextView;
import android.widget.CompoundButton;
import android.widget.DatePicker;
import android.widget.EditText;
import android.widget.NumberPicker;
import android.widget.TextView;
import android.widget.TimePicker;
import java.util.Arrays;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Map;
import java.util.Set;

/** What a view is, as far as covering it goes. On the main thread. */
final class Kinds {
    private static final Class<?>[] CANVAS = {Canvas.class};
    private static final Class<?>[] CHILD = {Canvas.class, View.class, long.class};

    /** Material's, whose names consumer-rules.pro keeps: the tabs, and the bars at the bottom and at the side. */
    private static final Set<String> TABS = new HashSet<>(Arrays.asList(
            "com.google.android.material.tabs.TabLayout", "com.google.android.material.navigation.NavigationBarView"));

    // by class: does it draw something of its own?
    private final Map<Class<?>, Boolean> drawing = new HashMap<>();
    private final Map<Class<?>, Boolean> over = new HashMap<>();

    /** Is it for typing or choosing? Then it never shows, not even in a piece the app chose to show. */
    static boolean isField(View v) {
        return v instanceof EditText || v instanceof NumberPicker || v instanceof DatePicker || v instanceof TimePicker || v instanceof CalendarView
                || (v instanceof TextView && isTyped((TextView) v)) || (!(v instanceof WebView) && v.onCheckIsTextEditor());
    }

    private static boolean isTyped(TextView v) {
        return v.getTransformationMethod() instanceof PasswordTransformationMethod || v.getKeyListener() != null;
    }

    /**
     * Is it something to pick, whose look says whether it was? The usual ones, with a box next to the text, are not here:
     * there, it is enough to cover the box.
     */
    static boolean isPicked(View v) {
        if (v instanceof CompoundButton) return !(v.getBackground() == null || isWave(v.getBackground()));
        if (!(v instanceof Checkable)) return false;
        if (v instanceof CheckedTextView) return true;
        // a Material button or card can always be one, and says so only when it is
        AccessibilityNodeInfo info = v.createAccessibilityNodeInfo();
        return info != null && info.isCheckable();
    }

    /** Does the app say that what is selected in {@code group} is a tab? By where it is on the screen, nobody knows. */
    @SuppressWarnings("deprecation") // TabWidget: an app may still have one
    static boolean isTab(ViewGroup group, View selected) {
        if (group instanceof android.widget.TabWidget) return true;
        View v = group;
        for (int i = 0; i < 2; i++) {
            for (Class<?> c = v.getClass(); c != null && !isAndroid(c); c = c.getSuperclass()) if (TABS.contains(c.getName())) return true;
            if (!(v.getParent() instanceof View)) break;
            v = (View) v.getParent();
        }
        // what a screen reader is told, also by Material's TabLayout and by a bar the app made
        AccessibilityNodeInfo info = selected.createAccessibilityNodeInfo();
        CharSequence said = info == null ? null : info.getClassName();
        return said != null && said.toString().endsWith("ActionBar$Tab");
    }

    /** Only the wave when it is touched, with nothing drawn before it. */
    static boolean isWave(Drawable background) {
        return background instanceof RippleDrawable && ((RippleDrawable) background).getNumberOfLayers() == 0;
    }

    /** Is what it shows from somewhere else: a web page, a video, a map, the camera? */
    @SuppressWarnings("deprecation") // KeyboardView: an app may still have one
    static boolean isElsewhere(View v) {
        return v instanceof WebView || v instanceof SurfaceView || v instanceof TextureView || v instanceof android.inputmethodservice.KeyboardView;
    }

    /** Does its class, or one between it and Android's, draw by itself? */
    boolean isDrawing(View v) {
        return is(v.getClass(), drawing, "onDraw", "draw", "dispatchDraw", "onDrawForeground");
    }

    /** May it draw over its children? */
    boolean isDrawingOver(View v) {
        Class<?> c = v.getClass();
        return !isKnown(c) && is(c, over, "draw", "dispatchDraw", "onDrawForeground");
    }

    // of the libraries every app has, which draw shadows and edges over what they hold
    private static boolean isKnown(Class<?> c) {
        String name = c.getName();
        return name.startsWith("androidx.") || name.startsWith("com.google.android.material.");
    }

    private static boolean is(Class<?> c, Map<Class<?>, Boolean> known, String... methods) {
        Boolean before = known.get(c);
        if (before != null) return before;
        boolean found = false;
        for (Class<?> each = c; each != null && !found && !isAndroid(each); each = each.getSuperclass()) {
            if (FitaReplayBridge.views().isPlain(each)) continue;
            for (String method : methods) found |= has(each, method, CANVAS);
            found |= methods[0].equals("draw") && has(each, "drawChild", CHILD);
        }
        known.put(c, found);
        return found;
    }

    @SuppressWarnings("ReferenceEquality") // it is that same loader
    private static boolean isAndroid(Class<?> c) {
        return c.getClassLoader() == View.class.getClassLoader();
    }

    private static boolean has(Class<?> c, String method, Class<?>[] with) {
        try {
            return c.getDeclaredMethod(method, with) != null;
        } catch (NoSuchMethodException e) {
            return false;
        } catch (Throwable e) {
            return true; // a class that cannot be looked at is one that draws
        }
    }
}
