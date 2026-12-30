package sh.fita.android;

/**
 * How long a screen took: from what brought it to its first drawing. Android tells the three things apart, and not always
 * in this order: when it began, its name (known after the layout, when it is inside an {@code Activity}) and when it was
 * drawn. Without one of them, nothing is said.
 *
 * <p>Everything here runs on the main thread, in ms of a clock that never goes back.
 */
final class Drawing {
    /** Past this, something else was in the way. */
    static final long MAX_MS = 10_000;

    interface Listener {
        void drawn(String screen, long from, long to);
    }

    /** A screen that is on its way. */
    static final class Wait {
        private final long from;
        private final String before;
        private String name;
        private long to = -1;
        private boolean watched;

        private Wait(long from, String before) {
            this.from = from;
            this.before = before;
        }
    }

    private final Listener listener;
    private Wait waiting;

    Drawing(Listener listener) {
        this.listener = listener;
    }

    /** Something brings a screen, from {@code before}. Two in a row, before any is named or drawn, are one wait. */
    void begin(long from, String before) {
        if (waiting == null || waiting.name != null || waiting.to >= 0) waiting = new Wait(from, before);
    }

    /** What is on its way and has nobody waiting for its drawing yet; from now on, it has. Or {@code null}. */
    Wait watch() {
        if (waiting == null || waiting.watched) return null;
        waiting.watched = true;
        return waiting;
    }

    /** The screen that appeared. The one that already was there is not a new one. */
    void named(String name) {
        if (waiting == null) return;
        if (name.equals(waiting.before)) {
            waiting = null;
            return;
        }
        waiting.name = name;
        finish();
    }

    /** What {@link #watch} gave was drawn, unless another screen took its place before that. */
    void drawn(Wait wait, long now) {
        if (waiting != wait || wait.to >= 0) return;
        wait.to = now;
        finish();
    }

    /** The user left before the end. */
    void cancel() {
        waiting = null;
    }

    private void finish() {
        Wait done = waiting;
        if (done.name == null || done.to < 0) return;
        waiting = null;
        long took = done.to - done.from;
        if (took >= 0 && took <= MAX_MS) listener.drawn(done.name, done.from, done.to);
    }
}
