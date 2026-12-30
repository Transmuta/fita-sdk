package sh.fita.android;

import java.util.concurrent.CountDownLatch;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;

/** One thread, for what the app's should not do. It comes with the first task, and ends after a while with none. */
final class Worker {
    /** Past this, a task is thrown away: something is making them by the thousand. */
    static final int MAX_WAITING = 200;
    private static final int IDLE_S = 10;

    private final AtomicInteger pending = new AtomicInteger();
    private final ThreadPoolExecutor pool;

    Worker(String name, Device device) {
        pool = new ThreadPoolExecutor(1, 1, IDLE_S, TimeUnit.SECONDS, new LinkedBlockingQueue<>(MAX_WAITING), body -> Threads.create(() -> {
            device.senderThread();
            body.run();
        }, name), (task, full) -> pending.decrementAndGet());
        pool.allowCoreThreadTimeOut(true);
    }

    /** In the order they come. {@code task} takes care of its own errors. */
    void run(Runnable task) {
        pending.incrementAndGet();
        pool.execute(() -> {
            try {
                task.run();
            } finally {
                pending.decrementAndGet();
            }
        });
    }

    /** Waits until {@code deadline} (on the {@code System.nanoTime} clock) for what is already here. */
    void settle(long deadline) {
        if (pending.get() == 0) return;
        CountDownLatch reached = new CountDownLatch(1);
        run(reached::countDown);
        try {
            if (!reached.await(deadline - System.nanoTime(), TimeUnit.NANOSECONDS)) return;
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    /** Takes no more. */
    void close() {
        pool.shutdown();
    }
}
