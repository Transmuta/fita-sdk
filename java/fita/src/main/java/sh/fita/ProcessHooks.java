package sh.fita;

import java.util.function.Consumer;

/**
 * The hooks in the app's process: the error nobody handled and the end of the process. Neither changes how the
 * process ends. Each one returns how to turn it off.
 */
final class ProcessHooks {
    private ProcessHooks() {}

    /**
     * The handler for an unhandled error: it sends and writes as Java would, and passes the turn to the handler
     * the app already had. What ends the process (with 1, if it was the {@code main} thread) is the JVM itself,
     * after this, as without the SDK.
     *
     * @param capture sends the error, without waiting (the wait is up to {@link #onExit})
     * @param afterwards runs after the app's handler
     */
    @SuppressWarnings("ReferenceEquality") // the handler has no equals: it is ours, or it is not
    static Runnable onUncaught(Consumer<Throwable> capture, Runnable afterwards) {
        Thread.UncaughtExceptionHandler previous = Thread.getDefaultUncaughtExceptionHandler();
        Thread.UncaughtExceptionHandler handler = (thread, error) -> {
            // ThreadDeath is a thread the app asked to stop, and Java does not write it either
            boolean stopped = error instanceof ThreadDeath;
            if (!stopped) capture.accept(error);
            if (previous != null) previous.uncaughtException(thread, error);
            else if (!stopped) print(thread, error);
            afterwards.run();
        };
        Thread.setDefaultUncaughtExceptionHandler(handler);
        return () -> {
            // the app may have put its own on top
            if (Thread.getDefaultUncaughtExceptionHandler() == handler) Thread.setDefaultUncaughtExceptionHandler(previous);
        };
    }

    // the way ThreadGroup writes it
    private static void print(Thread thread, Throwable error) {
        try {
            System.err.print("Exception in thread \"" + thread.getName() + "\" ");
            error.printStackTrace(System.err);
        } catch (Throwable e) {
            // what cannot be written stays unwritten
        }
    }

    /**
     * At the end of the process ({@code main} finishing, {@code System.exit} and SIGTERM), runs
     * {@code body}. The JVM ends the same way, with the same code, after the hooks.
     */
    static Runnable onExit(Runnable body) {
        Thread hook = Threads.daemon(body, "fita-exit");
        try {
            Runtime.getRuntime().addShutdownHook(hook);
        } catch (IllegalStateException | SecurityException e) {
            return () -> {}; // the process is already ending, or the app does not allow it
        }
        return () -> {
            try {
                Runtime.getRuntime().removeShutdownHook(hook);
            } catch (IllegalStateException | SecurityException e) {
                // the process is already ending
            }
        };
    }
}
