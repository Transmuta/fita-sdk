package sh.fita;

import java.util.ArrayList;
import java.util.Collections;
import java.util.IdentityHashMap;
import java.util.List;
import java.util.Set;
import java.util.function.BiConsumer;
import java.util.function.Function;
import java.util.function.IntConsumer;

/**
 * A send queue: logs, errors, events, spans or metrics, each with its own.
 *
 * <p>It collects items and sends them at once, on whichever comes first: the interval (1 s), 500 items or
 * 1 MB. Without a connection, it holds up to the cap (10 MB on the server) and tries again after 1 s, 2 s,
 * 4 s… up to 5 min, honoring {@code Retry-After}. When full, it throws away the lowest priority first
 * ({@code debug}, then {@code info}), and errors are the last to go. Each queue sends on a daemon thread,
 * which does not keep the process open.
 *
 * <p>The queue of errors has one request per error, and sends up to {@code parallel} at once: one by one, a burst
 * would take minutes to arrive ({@code contract/sending.json}). The threads besides the first one end when there is
 * nothing left. After a failure, a single request tries again, and the others wait for it.
 */
final class Lane {
    private static final class Item {
        final byte[] data;
        final int priority;
        boolean flying; // in a request that has not come back

        Item(byte[] data, int priority) {
            this.data = data;
            this.priority = priority;
        }
    }

    final String name;
    private final int parallel;
    private final int maxItems;
    private final int maxBytes;
    private final long maxBuffer;
    private final long intervalNanos;
    private final Function<List<byte[]>, Transport.Result> sender;
    private final BiConsumer<Integer, String> onRefused;
    private final IntConsumer onDropped;

    private final Object lock = new Object();
    private List<Item> items = new ArrayList<>();
    private long bytes;
    private int sending; // the requests in flight
    private int extra; // the threads besides the first one
    private boolean closed;
    private double backoff;
    private int failures; // a request that left before the last failure says nothing about now
    private long wakeAt; // System.nanoTime; 0 = no backoff
    private Long due; // when to send; null = nothing to send
    private Thread thread;

    Lane(String name, int maxItems, int maxBytes, long maxBuffer, double intervalSeconds,
            Function<List<byte[]>, Transport.Result> sender, BiConsumer<Integer, String> onRefused, IntConsumer onDropped) {
        this(name, 1, maxItems, maxBytes, maxBuffer, intervalSeconds, sender, onRefused, onDropped);
    }

    Lane(String name, int parallel, int maxItems, int maxBytes, long maxBuffer, double intervalSeconds,
            Function<List<byte[]>, Transport.Result> sender, BiConsumer<Integer, String> onRefused, IntConsumer onDropped) {
        this.name = name;
        this.parallel = parallel;
        this.maxItems = maxItems;
        this.maxBytes = maxBytes;
        this.maxBuffer = maxBuffer;
        this.intervalNanos = (long) (intervalSeconds * 1e9);
        this.sender = sender;
        this.onRefused = onRefused;
        this.onDropped = onDropped;
    }

    /** How many items are waiting to be sent. Only the tests ask. */
    int size() {
        synchronized (lock) {
            return items.size();
        }
    }

    /** One more item, already in JSON. {@code priority}: 0 debug, 1 info, 2 warning, 3 error. */
    void push(byte[] data, int priority) {
        int dropped = 0;
        synchronized (lock) {
            if (closed) return;
            items.add(new Item(data, priority));
            bytes += data.length;
            if (bytes > maxBuffer) dropped = shed();
            long now = System.nanoTime();
            if (items.size() >= maxItems || bytes >= maxBytes) due = now;
            else if (due == null) due = now + intervalNanos;
            ensureThread();
            helpOut();
            lock.notifyAll();
        }
        if (dropped > 0 && onDropped != null) {
            try {
                onDropped.accept(dropped);
            } catch (RuntimeException e) {
                // the warning never stops the sending
            }
        }
    }

    /**
     * Asks to send now, without waiting. {@code false} if there is no thread to send (the JVM did not allow
     * creating one), and then whoever is waiting has to send on its own.
     */
    boolean requestFlush() {
        synchronized (lock) {
            if (items.isEmpty() && sending == 0) return true;
            wakeAt = 0;
            due = System.nanoTime();
            boolean started = ensureThread();
            helpOut();
            lock.notifyAll();
            return started;
        }
    }

    /** Waits for the queue to empty until {@code deadline} (on the {@code System.nanoTime} clock). */
    boolean await(boolean threaded, long deadline) {
        if (!threaded) return drainHere(deadline);
        synchronized (lock) {
            while (!items.isEmpty() || sending > 0) {
                long left = deadline - System.nanoTime();
                if (left <= 0) return false;
                if (!waitNanos(left)) return false;
            }
            return true;
        }
    }

    /** Accepts nothing else; what is already in the queue can still leave through a flush. */
    void close() {
        synchronized (lock) {
            closed = true;
            lock.notifyAll();
        }
    }

    // waits on the lock; false if the thread was interrupted (and gives the interruption back to it)
    @SuppressWarnings("WaitNotInLoop") // the loop, with the condition, is the caller's
    private boolean waitNanos(long nanos) {
        try {
            long ms = Math.max(1, nanos / 1_000_000);
            lock.wait(ms);
            return true;
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return false;
        }
    }

    // Full: the lowest priority leaves, from oldest to newest, until it is at 90% of the cap.
    private int shed() {
        double target = maxBuffer * 0.9;
        int dropped = 0;
        for (int priority = 0; priority < 4; priority++) {
            if (bytes <= target) break;
            List<Item> keep = new ArrayList<>(items.size());
            for (Item item : items) {
                if (bytes > target && item.priority == priority) {
                    bytes -= item.data.length;
                    dropped++;
                } else {
                    keep.add(item);
                }
            }
            items = keep;
        }
        return dropped;
    }

    private boolean ensureThread() {
        if (thread != null && thread.isAlive()) return true;
        thread = Threads.start(this::run, "fita-" + name);
        return thread != null;
    }

    private List<Item> take() {
        List<Item> batch = new ArrayList<>();
        int size = 0;
        for (Item item : items) {
            if (item.flying) continue;
            if (batch.size() >= maxItems) break;
            if (!batch.isEmpty() && size + item.data.length > maxBytes) break;
            batch.add(item);
            size += item.data.length;
        }
        for (Item item : batch) item.flying = true;
        sending++;
        return batch;
    }

    private boolean hasWaiting() {
        for (Item item : items) if (!item.flying) return true;
        return false;
    }

    // after a failure, one request at a time: with Fita down, twenty would be waiting for nothing
    private boolean mayFly() {
        return sending < (backoff > 0 ? 1 : parallel);
    }

    /** One more thread, if there is something to send now and all of them are busy. */
    private void helpOut() {
        if (parallel == 1 || sending < 1 + extra || !mayFly() || !hasWaiting()) return;
        extra++;
        if (Threads.start(this::help, "fita-" + name) == null) extra--;
    }

    private void help() {
        while (true) {
            List<Item> batch;
            int seen;
            synchronized (lock) {
                if (!mayFly() || !hasWaiting() || (wakeAt != 0 && wakeAt - System.nanoTime() > 0)) {
                    extra--;
                    return;
                }
                batch = take();
                seen = failures;
                helpOut();
            }
            boolean unused = deliver(batch, seen);
        }
    }

    private void run() {
        while (true) {
            List<Item> batch;
            int seen;
            synchronized (lock) {
                while (true) {
                    if (!hasWaiting() || !mayFly()) {
                        if (items.isEmpty()) due = null;
                        lock.notifyAll();
                        if (closed && items.isEmpty()) {
                            thread = null;
                            return;
                        }
                        try {
                            lock.wait(30_000);
                        } catch (InterruptedException e) {
                            // the thread is ours: carry on
                        }
                        continue;
                    }
                    long now = System.nanoTime();
                    long at = Math.max(due != null ? due : now, wakeAt == 0 ? now : wakeAt);
                    long delay = at - now;
                    if (delay <= 0) break;
                    try {
                        lock.wait(Math.max(1, delay / 1_000_000));
                    } catch (InterruptedException e) {
                        // carry on
                    }
                }
                batch = take();
                seen = failures;
                helpOut();
            }
            boolean unused = deliver(batch, seen);
        }
    }

    /**
     * Sends a batch and settles the queue. {@code false} when it should be tried again later. {@code seen}: the
     * failures there had been when it left.
     */
    private boolean deliver(List<Item> batch, int seen) {
        Transport.Result result;
        try {
            List<byte[]> data = new ArrayList<>(batch.size());
            for (Item item : batch) data.add(item.data);
            result = sender.apply(data);
            if (result == null) result = Transport.RETRY;
        } catch (Throwable e) {
            result = Transport.RETRY;
        }
        if (!result.ok && !result.retry) {
            // the warning goes out before the queue says it is empty: whoever waits for the flush already sees it
            try {
                onRefused.accept(result.status, result.code);
            } catch (RuntimeException e) {
                // the warning never stops the sending
            }
        }
        synchronized (lock) {
            sending--;
            long now = System.nanoTime();
            if (!result.ok && result.retry) {
                for (Item item : batch) item.flying = false;
                // the ones that left together fail together, and that is one failure
                if (seen == failures) {
                    failures++;
                    backoff = Transport.nextBackoff(backoff);
                    double wait = result.retryAfter >= 0 ? result.retryAfter : backoff;
                    wakeAt = now + (long) (wait * 1e9);
                    if (wakeAt == 0) wakeAt = 1;
                }
                due = now;
                lock.notifyAll();
                return false;
            }
            if (seen == failures) {
                backoff = 0;
                wakeAt = 0;
            }
            Set<Item> sent = Collections.newSetFromMap(new IdentityHashMap<>());
            sent.addAll(batch);
            List<Item> keep = new ArrayList<>(items.size());
            for (Item item : items) {
                if (sent.contains(item)) bytes -= item.data.length;
                else keep.add(item);
            }
            items = keep;
            // the rest is sent now, without waiting for the interval
            due = items.isEmpty() ? null : now;
            lock.notifyAll();
        }
        return true;
    }

    /** Sends on the caller's thread, until it is empty or until the deadline. */
    private boolean drainHere(long deadline) {
        while (System.nanoTime() < deadline) {
            List<Item> batch;
            int seen;
            synchronized (lock) {
                if (items.isEmpty()) return true;
                if (sending > 0) {
                    if (!waitNanos(Math.max(1, deadline - System.nanoTime()))) return false;
                    continue;
                }
                batch = take();
                seen = failures;
            }
            if (!deliver(batch, seen)) return false;
        }
        synchronized (lock) {
            return items.isEmpty() && sending == 0;
        }
    }
}
