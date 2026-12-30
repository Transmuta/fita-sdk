package sh.fita.android;

import java.util.ArrayList;
import java.util.List;

/**
 * A send queue, kept on the device: logs, errors or events, each with its own folder ({@link LaneDir}).
 *
 * <p>An item arrives in memory and, every 1 s (or 100 items, or 60 KB, whichever comes first), the batch becomes
 * a file in the queue's folder, already in the format it is sent in. Only then does the batch leave through the
 * network; the file is deleted when Fita confirms, or when Fita rejects it (a 4xx is not repeated). Offline,
 * the files wait, and sending is tried again after 1 s, 2 s, 4 s… up to 5 min, honoring {@code Retry-After}; if
 * the app is closed, they leave on the next launch. Anything past 24 h is thrown away.
 *
 * <p>The folder has a cap: when full, the lowest priority batch goes first ({@code debug}, then {@code info}),
 * from oldest to newest; errors have a folder of their own and are the last to go. Memory has a cap too, with
 * the same order. Each queue sends on a daemon thread, which does not keep the process open.
 *
 * <p>The errors' queue has one request per error, and up to {@code parallel} threads: the ones besides the first
 * come when all are busy, and end when there is nothing left. After a failure, a single request tries again.
 */
final class Lane {
    /** Sends a body that is ready. Never throws. */
    interface Sender {
        Transport.Result send(byte[] body);
    }

    /** Joins the items of a batch into the request body. */
    interface Joiner {
        byte[] join(List<byte[]> items);
    }

    /** Whoever tells the app what did not leave. */
    interface Watcher {
        /** Fita rejected it (4xx or redirect), and the batch was thrown away. */
        void refused(int status, String code);

        /** The queue filled up, and {@code count} items were thrown away. */
        void dropped(int count);
    }

    /** When what is in memory becomes a batch, and how much fits. */
    static final class Limits {
        final int items; // per batch
        final int bytes; // per batch
        final long memory;
        final long disk;
        final long intervalNanos;
        final int parallel; // requests at once

        Limits(int items, int bytes, long memory, long disk, long intervalMillis, int parallel) {
            this.items = items;
            this.bytes = bytes;
            this.memory = memory;
            this.disk = disk;
            this.intervalNanos = intervalMillis * 1_000_000;
            this.parallel = parallel;
        }
    }

    private static final int PRIORITIES = 4;
    private static final long IDLE_NANOS = 30_000_000_000L;

    private static final class Item {
        final byte[] data;
        final int priority;

        Item(byte[] data, int priority) {
            this.data = data;
            this.priority = priority;
        }
    }

    private final String name;
    private final LaneDir dir;
    private final Limits limits;
    private final Joiner joiner;
    private final Sender sender;
    private final Watcher watcher;
    private final Device device;

    private final Object lock = new Object();
    private List<Item> items = new ArrayList<>();
    private long memoryBytes;
    private final List<LaneDir.Batch> batches = new ArrayList<>();
    private long diskBytes;
    private boolean loaded;
    private int sending; // requests that have not come back
    private int clears; // what was taken from memory or read from the device before one of them does not come back
    private int persisting; // batches taken from memory that are not in the device's queue yet
    private boolean closed;
    private double backoff;
    private long wakeAt; // System.nanoTime; 0 = no backoff
    private Long due; // when what is in memory becomes a batch; null = nothing in memory
    private int failures;
    private Thread thread;
    private boolean idle; // the first thread is waiting for something to do
    private int extra; // the threads besides the first one
    private long gap; // nanoseconds between two requests, while there is more to send
    private Lane[] shared = {}; // those that take their part of the cap on the device first

    Lane(String name, LaneDir dir, Limits limits, Joiner joiner, Sender sender, Watcher watcher, Device device) {
        this.name = name;
        this.dir = dir;
        this.limits = limits;
        this.joiner = joiner;
        this.sender = sender;
        this.watcher = watcher;
        this.device = device;
    }

    /** Leaves {@code millis} between two requests: what was kept offline does not leave all at once. */
    void slowly(long millis) {
        gap = millis * 1_000_000;
    }

    /** The cap on the device is for this queue and {@code others} together, and they come first. */
    void after(Lane... others) {
        shared = others;
    }

    private long onDevice() {
        synchronized (lock) {
            return diskBytes;
        }
    }

    /** Starts the queue's thread, which begins by sending what was left on the device from last time. */
    void start() {
        synchronized (lock) {
            ensureThread();
        }
    }

    /** One more item, already in JSON. {@code priority}: 0 debug, 1 info, 2 warning, 3 error. */
    void push(byte[] data, int priority) {
        if (data.length > limits.memory) {
            // it would push out everything that is waiting, and Fita would not take it
            report(1);
            return;
        }
        int dropped = 0;
        synchronized (lock) {
            if (closed) return;
            items.add(new Item(data, priority));
            memoryBytes += data.length;
            if (memoryBytes > limits.memory) dropped = shedMemory();
            long now = System.nanoTime();
            if (items.size() >= limits.items || memoryBytes >= limits.bytes) due = now;
            else if (due == null) due = now + limits.intervalNanos;
            ensureThread();
            lock.notifyAll();
        }
        report(dropped);
    }

    /** Throws away everything, also what is on the device. What is in a request already left. */
    void clear() {
        synchronized (lock) {
            clears++;
            items = new ArrayList<>();
            memoryBytes = 0;
            due = null;
            for (LaneDir.Batch b : batches) b.discard();
            batches.clear();
            diskBytes = 0;
            loaded = true;
            lock.notifyAll();
        }
        dir.clear();
    }

    /** Asks to send now (what is in memory becomes a batch, and the backoff before the next attempt ends). */
    void wake() {
        synchronized (lock) {
            if (!items.isEmpty()) due = System.nanoTime();
            wakeAt = 0;
            ensureThread();
            lock.notifyAll();
        }
    }

    /** Sends what there is and waits until {@code deadline} (on the {@code System.nanoTime} clock). */
    boolean flush(long deadline) {
        wake();
        synchronized (lock) {
            while (busy()) {
                if (thread == null) return false;
                long left = deadline - System.nanoTime();
                if (left <= 0) return false;
                if (!waitNanos(left)) return false;
            }
            return true;
        }
    }

    /**
     * For the error that is about to take the app down: saves what is in memory, asks to send and waits for the
     * first attempt (or until {@code deadline}). Offline, the batch stays on the device for the next launch,
     * without spending the rest of the deadline.
     */
    void sendSoon(long deadline) {
        persistNow();
        int before;
        synchronized (lock) {
            before = failures;
        }
        wake();
        synchronized (lock) {
            while (busy() && failures == before && thread != null) {
                long left = deadline - System.nanoTime();
                if (left <= 0) return;
                if (!waitNanos(left)) return;
            }
        }
    }

    // called with the lock: there is still something to send (or what was left from last time has not been read yet)
    private boolean busy() {
        return !items.isEmpty() || persisting > 0 || !batches.isEmpty() || (dir.exists() && !loaded);
    }

    /** Saves on the device, now, what is in memory (the app went to the background, or is about to close). */
    void persistNow() {
        while (true) {
            List<Item> batch;
            int before;
            synchronized (lock) {
                if (items.isEmpty()) return;
                batch = take();
                before = clears;
                persisting++;
            }
            persist(batch, before);
        }
    }

    /** Accepts nothing else. What is in memory goes to the device, and the thread stops. */
    void close() {
        synchronized (lock) {
            closed = true;
            lock.notifyAll();
        }
        persistNow();
        // the batch the queue's thread is saving right now finishes saving first
        long deadline = System.nanoTime() + 1_000_000_000L;
        synchronized (lock) {
            while (persisting > 0 && deadline - System.nanoTime() > 0) {
                if (!waitNanos(deadline - System.nanoTime())) return;
            }
        }
    }

    // waits on the lock; false if the thread was interrupted (and gives the interruption back to it)
    @SuppressWarnings("WaitNotInLoop") // the loop, with the condition, is the caller's
    private boolean waitNanos(long nanos) {
        try {
            lock.wait(Clock.waitMillis(nanos));
            return true;
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return false;
        }
    }

    private void report(int dropped) {
        if (dropped > 0) watcher.dropped(dropped);
    }

    // Memory full: the lowest priority goes, from oldest to newest, down to 90% of the cap.
    private int shedMemory() {
        double target = limits.memory * 0.9;
        int dropped = 0;
        for (int priority = 0; priority < PRIORITIES; priority++) {
            if (memoryBytes <= target) break;
            List<Item> keep = new ArrayList<>(items.size());
            for (Item item : items) {
                if (memoryBytes > target && item.priority == priority) {
                    memoryBytes -= item.data.length;
                    dropped++;
                } else {
                    keep.add(item);
                }
            }
            items = keep;
        }
        return dropped;
    }

    // Folder full: the lowest priority batch goes, from oldest to newest, except those being sent now. Called
    // with the lock.
    private int shedDisk() {
        int dropped = 0;
        long room = limits.disk;
        for (Lane other : shared) room -= other.onDevice();
        while (diskBytes > room && batches.size() > 1) {
            LaneDir.Batch victim = null;
            for (LaneDir.Batch b : batches) if (!b.flying && (victim == null || b.priority < victim.priority)) victim = b;
            if (victim == null) break;
            remove(victim);
            dropped += victim.count;
        }
        return dropped;
    }

    // called with the lock
    private void remove(LaneDir.Batch b) {
        if (batches.remove(b)) diskBytes -= b.size;
        b.discard();
    }

    // called with the lock
    private void ensureThread() {
        if (closed) return;
        if (thread == null || !thread.isAlive()) {
            idle = false;
            thread = Threads.start(this::run, "fita-" + name);
        } else if (!idle) {
            help();
        }
    }

    // called with the lock: one more thread, if there is something it could do now
    private void help() {
        if (closed || !loaded || extra >= limits.parallel - 1 || !hasWork(System.nanoTime())) return;
        extra++;
        if (Threads.start(this::helper, "fita-" + name) == null) extra--;
    }

    private void helper() {
        try {
            device.senderThread();
            work(false);
        } finally {
            synchronized (lock) {
                extra--;
                lock.notifyAll();
            }
        }
    }

    // called with the lock
    private boolean hasWork(long now) {
        return isDue(now) || nextToSend(now) != null;
    }

    // called with the lock: does what is in memory become a batch now?
    private boolean isDue(long now) {
        return !items.isEmpty() && (closed || (due != null && now - due >= 0));
    }

    // called with the lock: the oldest batch nobody is sending. Null too during the backoff and with as many requests as
    // there can be, a single one after a failure
    private LaneDir.Batch nextToSend(long now) {
        if ((wakeAt != 0 && now - wakeAt < 0) || sending >= (backoff > 0 ? 1 : limits.parallel)) return null;
        for (LaneDir.Batch b : batches) if (!b.flying) return b;
        return null;
    }

    // called with the lock
    private List<Item> take() {
        List<Item> batch = new ArrayList<>();
        int size = 0;
        for (Item item : items) {
            if (batch.size() >= limits.items) break;
            if (!batch.isEmpty() && size + item.data.length > limits.bytes) break;
            batch.add(item);
            size += item.data.length;
        }
        items = new ArrayList<>(items.subList(batch.size(), items.size()));
        memoryBytes -= size;
        due = items.isEmpty() ? null : System.nanoTime();
        return batch;
    }

    /** The batch becomes a file (or stays in memory, without a folder) and enters the send queue. */
    private void persist(List<Item> batch, int before) {
        try {
            store(batch, before);
        } catch (Throwable e) {
            // no memory to join the batch: it is lost, and the queue carries on with the next ones
        } finally {
            synchronized (lock) {
                persisting--;
                lock.notifyAll();
            }
        }
    }

    private void store(List<Item> batch, int before) {
        List<byte[]> data = new ArrayList<>(batch.size());
        int priority = 0;
        for (Item item : batch) {
            data.add(item.data);
            priority = Math.max(priority, item.priority);
        }
        LaneDir.Batch saved = dir.save(joiner.join(data), priority, batch.size());
        int dropped;
        synchronized (lock) {
            if (clears != before) {
                saved.discard();
                return;
            }
            batches.add(saved);
            diskBytes += saved.size;
            dropped = shedDisk();
            lock.notifyAll();
        }
        report(dropped);
    }

    /** Puts in the queue the batches left on the device from last time, from oldest to newest. */
    private void load() {
        List<LaneDir.Batch> found = new ArrayList<>();
        int before;
        synchronized (lock) {
            before = clears;
        }
        try {
            found = dir.load();
        } catch (Throwable e) {
            // without reading the folder, carry on with what comes from now on
        }
        int dropped;
        synchronized (lock) {
            if (clears != before) return;
            for (LaneDir.Batch b : found) {
                // one saved since the app opened (it closed on launch) is already here: read again, it would go twice
                if (isKnown(b)) continue;
                batches.add(b);
                diskBytes += b.size;
            }
            LaneDir.sort(batches);
            dropped = shedDisk();
            loaded = true;
            lock.notifyAll();
        }
        report(dropped);
    }

    // called with the lock
    private boolean isKnown(LaneDir.Batch found) {
        for (LaneDir.Batch b : batches) if (b.isSameFile(found)) return true;
        return false;
    }

    private void run() {
        device.senderThread();
        boolean first;
        synchronized (lock) {
            first = !loaded;
        }
        if (first) load();
        work(true);
    }

    /** What each thread does: saves what is due and sends. The first one waits for more; the others end. */
    private void work(boolean first) {
        while (true) {
            List<Item> toPersist = null;
            LaneDir.Batch next = null;
            int seen;
            int before = 0;
            synchronized (lock) {
                while (true) {
                    long now = System.nanoTime();
                    if (isDue(now)) {
                        toPersist = take();
                        before = clears;
                        persisting++;
                        break;
                    }
                    if (closed) {
                        if (first) thread = null;
                        lock.notifyAll();
                        return;
                    }
                    next = nextToSend(now);
                    if (next != null) {
                        next.flying = true;
                        sending++;
                        break;
                    }
                    if (!first) return;
                    long wait = IDLE_NANOS;
                    if (!items.isEmpty() && due != null) wait = Math.min(wait, due - now);
                    if (!batches.isEmpty() && wakeAt != 0 && wakeAt - now > 0) wait = Math.min(wait, wakeAt - now);
                    lock.notifyAll();
                    idle = true;
                    try {
                        lock.wait(Clock.waitMillis(wait));
                    } catch (InterruptedException e) {
                        // the thread is ours: carry on
                    }
                    idle = false;
                }
                seen = failures;
                help();
            }
            if (toPersist != null) persist(toPersist, before);
            else deliver(next, seen);
        }
    }

    /** Sends a batch and settles the queue. {@code seen}: the failures there were when the request left. */
    private void deliver(LaneDir.Batch batch, int seen) {
        Transport.Result result;
        try {
            byte[] body = batch.body();
            // null: there is nothing left to send, and the batch just leaves the queue
            result = body == null ? null : sender.send(body);
            // the warning goes out before the queue says it is empty: whoever waits for the flush already sees it
            if (result != null && !result.ok && !result.retry) watcher.refused(result.status, result.code);
        } catch (Throwable e) {
            result = Transport.RETRY;
        }
        synchronized (lock) {
            sending--;
            batch.flying = false;
            boolean retry = result != null && result.retry;
            if (!retry) remove(batch);
            // of the requests that were out together, the first failure is the one that counts: the others do not make
            // the wait longer, and one that got through before it does not end it
            if (seen == failures) {
                if (retry) {
                    failures++;
                    backoff = Transport.nextBackoff(backoff);
                    double wait = result.retryAfter >= 0 ? result.retryAfter : backoff;
                    wakeAt = System.nanoTime() + (long) (wait * 1e9);
                    if (wakeAt == 0) wakeAt = 1;
                } else if (result != null && result.ok) {
                    backoff = 0;
                    wakeAt = gap == 0 || batches.isEmpty() ? 0 : System.nanoTime() + gap;
                }
            }
            lock.notifyAll();
        }
    }
}
