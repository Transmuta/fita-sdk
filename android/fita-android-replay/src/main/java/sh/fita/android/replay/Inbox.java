package sh.fita.android.replay;

import java.util.ArrayDeque;
import java.util.Deque;

/**
 * What happened in the app, in order. Most of it waits for the recording's thread; when the app is about to close, whoever
 * says so does all of it at once.
 */
final class Inbox {
    interface Later {
        void run(Runnable what);
    }

    private final Later later;
    private final Deque<Runnable> waiting = new ArrayDeque<>();
    private final Object turn = new Object();

    Inbox(Later later) {
        this.later = later;
    }

    void add(Runnable what) {
        put(what);
        later.run(this::empty);
    }

    /** Does it now, after what came before. */
    void now(Runnable what) {
        put(what);
        empty();
    }

    private void put(Runnable what) {
        synchronized (waiting) {
            waiting.addLast(what);
        }
    }

    private void empty() {
        synchronized (turn) {
            while (true) {
                Runnable next;
                synchronized (waiting) {
                    next = waiting.pollFirst();
                }
                if (next == null) return;
                next.run();
            }
        }
    }
}
