package sh.fita.android;

/**
 * The burst cap on logs ({@code contract/burst.json}): a loop that logs without stopping spends the plan's GB before
 * anyone sees it. Within a window, at most {@code max} logs go out; the window starts with the first log after the
 * previous one ended. What was dropped is said once, in a log of the SDK's own, before the next window's first log or
 * at the flush. Logs at warn and above count apart: a flood of info cannot bury them.
 */
final class Burst {
    static final int MAX = 10_000;
    static final long PERIOD_MS = 5000;

    private final Window low;
    private final Window high;

    /** {@code max} 0 turns the cap off. */
    Burst(int max, long periodMs) {
        low = new Window(max, periodMs);
        high = new Window(max, periodMs);
    }

    /** The fate of a log, and how many the window before it dropped, to say first (0 for none). */
    static final class Entry {
        static final Entry KEPT = new Entry(true, 0);
        final boolean keep;
        final int dropped;

        Entry(boolean keep, int dropped) {
            this.keep = keep;
            this.dropped = dropped;
        }
    }

    /** A log written at {@code now}, in milliseconds. {@code urgent}: at warn or above. */
    Entry admit(long now, boolean urgent) {
        return (urgent ? high : low).admit(now);
    }

    /** How many were dropped and not said yet, at the flush. The window goes on, counting drops from zero. */
    int drain() {
        return low.drain() + high.drain();
    }

    static String message(int dropped) {
        return "fita: " + dropped + " logs dropped by the burst cap";
    }

    private static final class Window {
        private final int max;
        private final long periodMs;
        private boolean open;
        private long start;
        private int count;
        private int dropped;

        Window(int max, long periodMs) {
            this.max = max;
            this.periodMs = periodMs;
        }

        synchronized Entry admit(long now) {
            if (max <= 0) return Entry.KEPT;
            int before = 0;
            // a clock set back opens a new window: waiting for it to catch up could take hours
            if (!open || now - start >= periodMs || now < start) {
                before = dropped;
                open = true;
                start = now;
                count = 0;
                dropped = 0;
            }
            boolean keep = count < max;
            if (keep) count++;
            else dropped++;
            return keep && before == 0 ? Entry.KEPT : new Entry(keep, before);
        }

        synchronized int drain() {
            int n = dropped;
            dropped = 0;
            return n;
        }
    }
}
