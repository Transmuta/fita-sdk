package sh.fita.android;

import java.util.ArrayList;
import java.util.List;

/**
 * A send queue, kept on the device: logs, errors or events, each with its own folder ({@link LaneDir}).
 *
 * <p>An item arrives in memory and, every 1 s (or 500 items, or 1 MB, whichever comes first), the batch becomes
 * a file in the queue's folder, already in the format it is sent in. Only then does the batch leave through the
 * network; the file is deleted when Fita confirms, or when Fita rejects it (a 4xx is not repeated). Offline,
 * the files wait, and sending is tried again after 1 s, 2 s, 4 s… up to 5 min, honoring {@code Retry-After}; if
 * the app is closed, they leave on the next launch. Anything past 24 h is thrown away.
 *
 * <p>The folder has a cap: when full, the lowest priority batch goes first ({@code debug}, then {@code info}),
 * from oldest to newest; errors have a folder of their own and are the last to go. Memory has a cap too, with
 * the same order. Each queue sends on a daemon thread, which does not keep the process open.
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

        Limits(int items, int bytes, long memory, long disk, long intervalMillis) {
            this.items = items;
            this.bytes = bytes;
            this.memory = memory;
            this.disk = disk;
            this.intervalNanos = intervalMillis * 1_000_000;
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
    private boolean sending;
    private int persisting; // batches taken from memory that are not in the device's queue yet
    private boolean closed;
    private double backoff;
    private long wakeAt; // System.nanoTime; 0 = no backoff
    private Long due; // when what is in memory becomes a batch; null = nothing in memory
    private int failures;
    private Thread thread;

    Lane(String name, LaneDir dir, Limits limits, Joiner joiner, Sender sender, Watcher watcher, Device device) {
        this.name = name;
        this.dir = dir;
        this.limits = limits;
        this.joiner = joiner;
        this.sender = sender;
        this.watcher = watcher;
        this.device = device;
    }

    /** Starts the queue's thread, which begins by sending what was left on the device from last time. */
    void start() {
        synchronized (lock) {
            ensureThread();
        }
    }

    /** One more item, already in JSON. {@code priority}: 0 debug, 1 info, 2 warning, 3 error. */
    void push(byte[] data, int priority) {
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
        return !items.isEmpty() || persisting > 0 || !batches.isEmpty() || sending || (dir.exists() && !loaded);
    }

    /** Saves on the device, now, what is in memory (the app went to the background, or is about to close). */
    void persistNow() {
        while (true) {
            List<Item> batch;
            synchronized (lock) {
                if (items.isEmpty()) return;
                batch = take();
                persisting++;
            }
            persist(batch);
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

    // Folder full: the lowest priority batch goes, from oldest to newest, except the one being sent now. Called
    // with the lock.
    private int shedDisk() {
        int dropped = 0;
        while (diskBytes > limits.disk && batches.size() > 1) {
            LaneDir.Batch victim = null;
            for (int i = sending ? 1 : 0; i < batches.size(); i++) {
                LaneDir.Batch b = batches.get(i);
                if (victim == null || b.priority < victim.priority) victim = b;
            }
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
        if (closed || (thread != null && thread.isAlive())) return;
        thread = Threads.start(this::run, "fita-" + name);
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
    private void persist(List<Item> batch) {
        try {
            store(batch);
        } catch (Throwable e) {
            // no memory to join the batch: it is lost, and the queue carries on with the next ones
        } finally {
            synchronized (lock) {
                persisting--;
                lock.notifyAll();
            }
        }
    }

    private void store(List<Item> batch) {
        List<byte[]> data = new ArrayList<>(batch.size());
        int priority = 0;
        for (Item item : batch) {
            data.add(item.data);
            priority = Math.max(priority, item.priority);
        }
        LaneDir.Batch saved = dir.save(joiner.join(data), priority, batch.size());
        int dropped;
        synchronized (lock) {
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
        try {
            found = dir.load();
        } catch (Throwable e) {
            // without reading the folder, carry on with what comes from now on
        }
        int dropped;
        synchronized (lock) {
            batches.addAll(found);
            LaneDir.sort(batches);
            for (LaneDir.Batch b : found) diskBytes += b.size;
            dropped = shedDisk();
            loaded = true;
            lock.notifyAll();
        }
        report(dropped);
    }

    private void run() {
        device.senderThread();
        boolean first;
        synchronized (lock) {
            first = !loaded;
        }
        if (first) load();
        while (true) {
            List<Item> toPersist = null;
            LaneDir.Batch next = null;
            synchronized (lock) {
                while (true) {
                    long now = System.nanoTime();
                    if (!items.isEmpty() && (closed || (due != null && now >= due))) {
                        toPersist = take();
                        persisting++;
                        break;
                    }
                    if (closed && items.isEmpty()) {
                        thread = null;
                        lock.notifyAll();
                        return;
                    }
                    if (!batches.isEmpty() && (wakeAt == 0 || now >= wakeAt)) {
                        next = batches.get(0);
                        sending = true;
                        break;
                    }
                    long wait = IDLE_NANOS;
                    if (!items.isEmpty() && due != null) wait = Math.min(wait, due - now);
                    if (!batches.isEmpty()) wait = Math.min(wait, wakeAt - now);
                    lock.notifyAll();
                    try {
                        lock.wait(Clock.waitMillis(wait));
                    } catch (InterruptedException e) {
                        // the thread is ours: carry on
                    }
                }
            }
            if (toPersist != null) persist(toPersist);
            else deliver(next);
        }
    }

    /** Sends a batch and settles the queue. */
    private void deliver(LaneDir.Batch batch) {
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
            sending = false;
            if (result != null && result.retry) {
                failures++;
                backoff = Transport.nextBackoff(backoff);
                double wait = result.retryAfter >= 0 ? result.retryAfter : backoff;
                wakeAt = System.nanoTime() + (long) (wait * 1e9);
                if (wakeAt == 0) wakeAt = 1;
            } else {
                if (result != null && result.ok) {
                    backoff = 0;
                    wakeAt = 0;
                }
                remove(batch);
            }
            lock.notifyAll();
        }
    }
}
