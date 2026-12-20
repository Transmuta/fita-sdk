package sh.fita.android;

/**
 * The main thread blocked for 5 s or more (the ANR), with its stack at that moment: it is what the watchdog
 * sends as an error. The app does not close because of it; Android is the one that decides.
 */
final class ApplicationNotResponding extends RuntimeException {
    private static final long serialVersionUID = 1L;

    ApplicationNotResponding(long ms, StackTraceElement[] mainStack) {
        super("the main thread was blocked for more than " + (ms / 1000) + " s (ANR)");
        setStackTrace(mainStack != null ? mainStack : new StackTraceElement[0]);
    }

    @Override
    public synchronized Throwable fillInStackTrace() {
        // the stack is the main thread's, not the watchdog's
        return this;
    }
}
