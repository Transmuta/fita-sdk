package sh.fita.android.replay;

import android.view.MotionEvent;
import android.view.Window;
import java.lang.reflect.InvocationTargetException;
import java.lang.reflect.Proxy;

/**
 * Where a finger comes down on a window, and goes up again without having moved. It stands before the window's own callback
 * ({@code Activity}, or {@code Dialog}), which gets everything as it would without the SDK.
 */
final class Fingers {
    interface Listener {
        /** On the screen, in pixels. {@code false}: where it was may not be told. */
        boolean down(float x, float y);

        /** The finger that came down at this place is up. */
        void tapped(float x, float y, long at);
    }

    private final Listener listener;
    private final float slop;
    private float x;
    private float y;
    private long at;
    private boolean isTap;
    private boolean isDown;

    /** {@code slop}: how far a finger goes before it is dragging something. */
    Fingers(Listener listener, float slop) {
        this.listener = listener;
        this.slop = slop;
    }

    /** Is one on the screen now? */
    boolean isDown() {
        return isDown;
    }

    /** Follows {@code window}, if nobody here does yet. */
    void follow(Window window) {
        Window.Callback before = window.getCallback();
        if (before == null || (Proxy.isProxyClass(before.getClass()) && Proxy.getInvocationHandler(before) instanceof Before)) return;
        window.setCallback((Window.Callback) Proxy.newProxyInstance(Fingers.class.getClassLoader(), new Class<?>[] {Window.Callback.class}, new Before(before)));
    }

    private final class Before implements java.lang.reflect.InvocationHandler {
        private final Window.Callback next;

        Before(Window.Callback next) {
            this.next = next;
        }

        @Override
        public Object invoke(Object proxy, java.lang.reflect.Method method, Object[] args) throws Throwable {
            if (args != null && args.length == 1 && args[0] instanceof MotionEvent && method.getName().equals("dispatchTouchEvent")) see((MotionEvent) args[0]);
            try {
                return method.invoke(next, args);
            } catch (InvocationTargetException e) {
                throw e.getCause() == null ? e : e.getCause(); // the app's own error, as it would be without this
            }
        }
    }

    void see(MotionEvent e) {
        try {
            int action = e.getActionMasked();
            isDown = action != MotionEvent.ACTION_UP && action != MotionEvent.ACTION_CANCEL;
            switch (action) {
                case MotionEvent.ACTION_DOWN:
                    x = e.getRawX();
                    y = e.getRawY();
                    at = System.currentTimeMillis();
                    isTap = listener.down(x, y);
                    break;
                case MotionEvent.ACTION_MOVE:
                    if (isTap && Math.hypot(e.getRawX() - x, e.getRawY() - y) > slop) isTap = false;
                    break;
                case MotionEvent.ACTION_UP:
                    if (isTap) listener.tapped(x, y, at);
                    isTap = false;
                    break;
                case MotionEvent.ACTION_CANCEL:
                case MotionEvent.ACTION_POINTER_DOWN:
                    isTap = false;
                    break;
                default:
                    break;
            }
        } catch (Throwable t) {
            isTap = false; // never takes the app down
        }
    }
}
