package sh.fita.android.replay;

import android.annotation.SuppressLint;
import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.Rect;
import android.os.Build;
import android.os.Debug;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Looper;
import android.os.PowerManager;
import android.os.SystemClock;
import android.view.PixelCopy;
import android.view.View;
import android.view.Window;
import android.view.WindowInsets;
import android.view.WindowManager;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * When a picture is taken and how: the views are read on the main thread, which is short, and all the rest is on another
 * one. What the window looks like only comes in as a few points, for the colours; and the pixels of a piece the app chose
 * to show are copied apart, only that piece.
 */
@SuppressLint("NewApi") // FitaReplay turns nothing on before Android 8
final class Camera implements Windows.Listener, Fingers.Listener {
    /** One point of the window for each square of this many dp. */
    private static final int POINT_DP = 6;
    /** After something changes, for what comes with it to change too. */
    private static final long SETTLE_MS = 100;
    private static final long DEVICE_MS = 10_000;
    private static final long COPY_MS = 1000;
    private static final int MAX_SHOWN = 4;
    private static final int MAX_FAILED = 3;

    private final Recorder recorder;
    private final Pace pace = new Pace();
    private final Reader reader;
    private final Windows windows = new Windows(this);
    private final Fingers fingers;
    private final Painter painter = new Painter();
    private final PowerManager power;
    private final Runnable whenTooMuch;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final HandlerThread thread = new HandlerThread("fita-replay", android.os.Process.THREAD_PRIORITY_BACKGROUND);
    private final Handler worker;
    /** Grows with each screen: a picture that took too long is not of the next one. */
    private final AtomicInteger turn = new AtomicInteger();

    // on the main thread
    private Scene seen;
    private boolean isScheduled;
    private boolean isBusy;
    private boolean isDirty;
    private int failed; // in a row
    private long last;
    // on the other one
    private Bitmap points;
    private long looked = -DEVICE_MS;
    private volatile boolean closed;

    Camera(Context app, Recorder recorder, Map<View, Boolean> chosen, float slop, Runnable whenTooMuch) {
        this.recorder = recorder;
        this.whenTooMuch = whenTooMuch;
        reader = new Reader(chosen);
        fingers = new Fingers(this, slop);
        power = (PowerManager) app.getSystemService(Context.POWER_SERVICE);
        thread.start();
        worker = new Handler(thread.getLooper());
    }

    Handler worker() {
        return worker;
    }

    Windows windows() {
        return windows;
    }

    void follow(Window window) {
        fingers.follow(window);
    }

    /** Another screen is in front. From any thread. */
    void turn() {
        turn.incrementAndGet();
        main.post(this::drew);
    }

    @Override
    public void front(Window window) {
        fingers.follow(window);
    }

    // ----- when -----

    @Override
    public void drew() {
        isDirty = true;
        if (isScheduled || isBusy || closed) return;
        isScheduled = true;
        main.postDelayed(this::take, Math.max(SETTLE_MS, last + pace.interval() - SystemClock.uptimeMillis()));
    }

    private void take() {
        isScheduled = false;
        if (closed) return;
        try {
            long now = System.currentTimeMillis();
            last = SystemClock.uptimeMillis();
            if (!recorder.isOn(now) || pace.isPaused()) {
                // not yet, right after a screen that is not recorded: what is on this one is still to be taken
                if (recorder.isOn(now + Pace.USUAL_MS)) drew();
                return;
            }
            isDirty = false;
            int of = turn.get();
            List<View> roots = windows.roots();
            if (roots.isEmpty()) return;
            // of processor: a device busy with something else is not a recording that weighs
            long from = Debug.threadCpuTimeNanos();
            Scene scene = read(roots, now);
            double took = (Debug.threadCpuTimeNanos() - from) / 1e6;
            isBusy = true;
            worker.post(() -> look(scene, roots, of, took));
        } catch (Throwable e) {
            // this one is lost: the app does not notice, and there will be another
        }
    }

    private void done() {
        isBusy = false;
        if (isDirty) drew();
    }

    // ----- what is on the screen, on the main thread -----

    private Scene read(List<View> roots, long now) {
        View front = roots.get(0);
        int[] at = new int[2];
        front.getLocationOnScreen(at);
        Area screen = new Area(at[0], at[1], at[0] + front.getWidth(), at[1] + front.getHeight());
        Scene scene = new Scene(screen, front.getResources().getDisplayMetrics().density, now, windows.drawn());
        int keyboard = 0;
        for (int i = 0; i < roots.size(); i++) {
            View root = roots.get(i);
            root.getLocationOnScreen(at);
            WindowManager.LayoutParams how = Windows.how(root);
            int flags = how == null ? 0 : how.flags;
            Area window = new Area(at[0], at[1], at[0] + root.getWidth(), at[1] + root.getHeight());
            scene.windows.add(window);
            if (i > 0 && (flags & WindowManager.LayoutParams.FLAG_DIM_BEHIND) != 0) {
                scene.add(Block.SHADE, screen, Math.round(Math.min(1, Math.max(0, how.dimAmount)) * 255) << 24);
            }
            if ((flags & WindowManager.LayoutParams.FLAG_SECURE) != 0) {
                scene.add(Block.SECRET, window.in(screen), 0);
                scene.close(window);
            } else {
                reader.read(root, at[0], at[1], scene);
            }
            keyboard = Math.max(keyboard, keyboard(root, scene));
        }
        // the keyboard is of the system: only where it is, which is what the user sees of the screen
        if (keyboard > 0) scene.add(Block.QUIET, new Area(screen.left, screen.bottom - keyboard, screen.right, screen.bottom), 0);
        scene.end();
        seen = scene;
        return scene;
    }

    @SuppressWarnings("deprecation") // before Android 11, what covers the bottom only says how much
    private static int keyboard(View root, Scene scene) {
        WindowInsets insets = root.getRootWindowInsets();
        if (insets == null) return 0;
        if (Build.VERSION.SDK_INT >= 30) return insets.isVisible(WindowInsets.Type.ime()) ? insets.getInsets(WindowInsets.Type.ime()).bottom : 0;
        int bottom = insets.getSystemWindowInsetBottom();
        return bottom > scene.pixels(120) ? bottom : 0;
    }

    // ----- its colours, on the other thread -----

    private void look(Scene scene, List<View> roots, int of, double onMain) {
        long from = SystemClock.currentThreadTimeMillis();
        List<Palette> palettes = new ArrayList<>();
        Map<Block, Bitmap> shown = new HashMap<>();
        boolean ok = false;
        try {
            device();
            Window front = windows.front();
            for (int i = 0; i < roots.size(); i++) palettes.add(palette(roots.get(i), i == 0 ? front : null, scene, i));
            ok = palettes.get(0) != null && pieces(scene, roots, front, shown);
        } catch (Throwable e) {
            // the window is gone: this picture is thrown away
        }
        if (!ok) {
            main.post(() -> {
                // a window has nothing to look at before its first drawing; one that never has is let go
                if (++failed <= MAX_FAILED) isDirty = true;
                done();
            });
            return;
        }
        double soFar = SystemClock.currentThreadTimeMillis() - from;
        if (shown.isEmpty()) {
            finish(scene, palettes, shown, of, onMain, soFar);
            return;
        }
        // The main thread only gets here after what was about to be drawn was drawn. If nothing was since the views were
        // read, and no finger is moving anything, the pixels are of what was read; otherwise, no pixel stays.
        main.post(() -> {
            boolean isSame = windows.drawn() == scene.drawn && !fingers.isDown();
            worker.post(() -> {
                if (!isSame) {
                    recycle(shown);
                    scene.coverShown();
                }
                finish(scene, palettes, shown, of, onMain, soFar);
            });
        });
    }

    private static void recycle(Map<Block, Bitmap> shown) {
        for (Bitmap b : shown.values()) b.recycle();
        shown.clear();
    }

    private void finish(Scene scene, List<Palette> palettes, Map<Block, Bitmap> shown, int of, double onMain, double soFar) {
        long from = SystemClock.currentThreadTimeMillis();
        try {
            String picture = closed || of != turn.get() ? null : painter.paint(scene, palettes, shown, recorder.isBlank());
            if (picture != null && of == turn.get()) recorder.frame(picture, scene.dp(scene.screen.width()), scene.dp(scene.screen.height()), scene.at);
        } catch (Throwable e) {
            // no memory for it, maybe: this one is thrown away
        }
        recycle(shown);
        pace.took(onMain, soFar + SystemClock.currentThreadTimeMillis() - from);
        if (pace.isOver()) whenTooMuch.run();
        main.post(() -> {
            failed = 0;
            done();
        });
    }

    private void device() {
        long now = SystemClock.uptimeMillis();
        if (now - looked < DEVICE_MS) return;
        looked = now;
        int heat = Build.VERSION.SDK_INT >= 29 ? power.getCurrentThermalStatus() : 0;
        pace.device(power.isPowerSaveMode() || heat >= 2, heat >= 3); // PowerManager's MODERATE and SEVERE
    }

    /** A few points of the window; for a dialog before Android 14, which cannot be looked at, a palette without them. */
    private Palette palette(View root, Window window, Scene scene, int index) throws InterruptedException {
        Area area = scene.windows.get(index);
        int width = Math.max(1, scene.dp(scene.screen.width()) / POINT_DP);
        int height = Math.max(1, scene.dp(scene.screen.height()) / POINT_DP);
        if (points == null || points.getWidth() != width || points.getHeight() != height) points = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888);
        // without the margin some windows have around them, for the shadow
        Rect whole = new Rect(0, 0, area.width(), area.height());
        if (!copy(root, window, whole, points)) return window == null ? new Palette(null, 0, 0, area) : null;
        int[] colours = new int[width * height];
        points.getPixels(colours, 0, width, 0, 0, width, height);
        points.eraseColor(0);
        return new Palette(colours, width, height, area);
    }

    /** The pixels of what the app shows, each piece apart. */
    private boolean pieces(Scene scene, List<View> roots, Window front, Map<Block, Bitmap> shown) throws InterruptedException {
        if (!scene.hasShown()) return true;
        float scale = Painter.scale(scene.screen);
        for (Block b : scene.blocks()) {
            if (b.kind != Block.SHOWN || shown.size() >= MAX_SHOWN || scene.isFull()) continue;
            Area window = scene.windows.get(b.window);
            Bitmap piece = Bitmap.createBitmap(Math.max(1, Math.round(b.area.width() * scale)), Math.max(1, Math.round(b.area.height() * scale)), Bitmap.Config.ARGB_8888);
            Rect source = new Rect(b.area.left - window.left, b.area.top - window.top, b.area.right - window.left, b.area.bottom - window.top);
            if (copy(roots.get(b.window), b.window == 0 ? front : null, source, piece)) shown.put(b, piece);
            else piece.recycle();
        }
        return true;
    }

    /** {@code false}: it could not be copied, and {@code into} is not to be used. */
    private static boolean copy(View root, Window window, Rect source, Bitmap into) throws InterruptedException {
        CountDownLatch done = new CountDownLatch(1);
        int[] result = {-1};
        if (window != null) {
            // the answer comes on another thread: this one waits for it
            PixelCopy.request(window, source, into, r -> {
                result[0] = r;
                done.countDown();
            }, new Handler(Looper.getMainLooper()));
        } else {
            if (Build.VERSION.SDK_INT < 34) return false;
            PixelCopy.request(PixelCopy.Request.Builder.ofWindow(root).setSourceRect(source).setDestinationBitmap(into).build(), Runnable::run, r -> {
                result[0] = r.getStatus();
                done.countDown();
            });
        }
        return done.await(COPY_MS, TimeUnit.MILLISECONDS) && result[0] == PixelCopy.SUCCESS;
    }

    // ----- the fingers, on the main thread -----

    @Override
    public boolean down(float x, float y) {
        long now = System.currentTimeMillis();
        if (closed || !recorder.isOn(now)) return false;
        if (seen == null || seen.drawn != windows.drawn()) {
            // a keypad may have just appeared: without knowing, the place is not told
            List<View> roots = windows.roots();
            if (!pace.isLight() || roots.isEmpty()) return false;
            read(roots, now);
        }
        return seen.mayTell(Math.round(x), Math.round(y));
    }

    @Override
    public void tapped(float x, float y, long at) {
        Area screen = seen.screen;
        int width = seen.dp(screen.width());
        int height = seen.dp(screen.height());
        int left = seen.dp(x - screen.left);
        int top = seen.dp(y - screen.top);
        int of = turn.get();
        worker.post(() -> {
            if (of == turn.get()) recorder.touch(left, top, width, height, at);
        });
    }

    /** From the main thread. */
    void close() {
        closed = true;
        windows.stop();
        seen = null;
        worker.post(() -> {
            painter.close();
            if (points != null) points.recycle();
            points = null;
        });
        thread.quitSafely();
    }
}
