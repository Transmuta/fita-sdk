package sh.fita.android;

import android.os.Debug;
import android.os.Handler;
import android.os.Looper;

/**
 * The ANR watchdog, like Sentry's: with the app in the foreground, it sends a message to the main thread and
 * waits for the answer. Without an answer in 5 s, it sends an error with the main thread's stack, once per
 * hang. With the app in the background, or with the debugger attached (which stops the thread on purpose), the
 * watchdog rests.
 */
class Watchdog {
    private static final long TIMEOUT_MS = 5000;
    private static final long STEP_MS = 500;

    private final Client client;
    private final long timeoutMs;
    private final long stepMs;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final Object lock = new Object();
    private boolean active;
    private boolean stopped;
    private long asked; // the number of the last message
    private long answered; // the last one the main thread answered
    private Thread thread;

    Watchdog(Client client) {
        this(client, TIMEOUT_MS, STEP_MS);
    }

    /** With other times, so that the tests do not wait 5 s. */
    Watchdog(Client client, long timeoutMs, long stepMs) {
        this.client = client;
        this.timeoutMs = timeoutMs;
        this.stepMs = stepMs;
    }

    /** The app came to the foreground. */
    void resume() {
        synchronized (lock) {
            if (stopped) return;
            active = true;
            if (thread == null || !thread.isAlive()) thread = Threads.start(this::run, "fita-anr");
            lock.notifyAll();
        }
    }

    /** The app went to the background. */
    void pause() {
        synchronized (lock) {
            active = false;
        }
    }

    /** The SDK was turned off. */
    void stop() {
        synchronized (lock) {
            stopped = true;
            active = false;
            lock.notifyAll();
        }
    }

    /** Puts the message in the main thread's queue. In the tests, the test is the one that answers. */
    void ask(Runnable answer) {
        main.post(answer);
    }

    private void run() {
        boolean reported = false;
        try {
            while (true) {
                long question = next();
                if (question < 0) return;
                ask(() -> answer(question));
                reported = watch(question, reported);
            }
        } catch (InterruptedException e) {
            // someone told the thread to stop: resume creates another
        }
    }

    /** Waits for the app to be in the foreground and returns the number of the next message; -1 means stop. */
    private long next() throws InterruptedException {
        synchronized (lock) {
            while (!active && !stopped) lock.wait();
            return stopped ? -1 : ++asked;
        }
    }

    private void answer(long question) {
        synchronized (lock) {
            answered = Math.max(answered, question);
        }
    }

    /**
     * Waits for the answer to the message, or for the app to leave the foreground. {@code reported}: the
     * current hang was already sent. Returns the same, for the next message.
     */
    private boolean watch(long question, boolean reported) throws InterruptedException {
        boolean sent = reported;
        for (long waited = stepMs; ; waited += stepMs) {
            Thread.sleep(stepMs);
            synchronized (lock) {
                if (answered >= question) return false; // it answered: the next hang is another one
                if (stopped || !active) return sent;
            }
            if (waited >= timeoutMs && !sent && !Debug.isDebuggerConnected() && !Debug.waitingForDebugger()) {
                sent = true;
                client.anr(new ApplicationNotResponding(waited, mainStack()));
            }
        }
    }

    private static StackTraceElement[] mainStack() {
        try {
            return Looper.getMainLooper().getThread().getStackTrace();
        } catch (Throwable e) {
            return new StackTraceElement[0];
        }
    }
}
