package sh.fita.android;

/**
 * The SDK's threads: daemon (they do not keep the process open), named {@code fita-…} (so they show up that way
 * in an ANR report and in the profiler) and with background priority.
 */
final class Threads {
    private Threads() {}

    /**
     * One that did not start yet. An error that escapes {@code body} ends the thread, and only the thread: on
     * Android, it would close the app. Whoever needs the thread creates another when it sees that it ended.
     */
    @SuppressWarnings("ThreadPriorityCheck") // nothing here depends on priority: it is only so as not to compete with the screen
    static Thread create(Runnable body, String name) {
        Thread t = new Thread(null, () -> {
            try {
                body.run();
            } catch (Throwable e) {
                // out of memory, for example: the app does not close because of the SDK
            }
        }, name, 0);
        t.setDaemon(true);
        t.setPriority(Thread.MIN_PRIORITY + 1);
        return t;
    }

    /** Creates and starts. Returns {@code null} if it could not (no memory for the thread). */
    static Thread start(Runnable body, String name) {
        try {
            Thread t = create(body, name);
            t.start();
            return t;
        } catch (Throwable e) {
            return null;
        }
    }
}
