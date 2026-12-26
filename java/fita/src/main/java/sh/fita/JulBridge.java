package sh.fita;

import java.util.function.BooleanSupplier;
import java.util.logging.Formatter;
import java.util.logging.Handler;
import java.util.logging.Level;
import java.util.logging.LogRecord;
import java.util.logging.Logger;
import java.util.logging.SimpleFormatter;

/** The extra handler at the root of {@code java.util.logging}: what the app already writes through it is sent too. */
final class JulBridge extends Handler {
    private static final Formatter FORMAT = new SimpleFormatter();

    private final Guard guard;
    private final Logs logs;
    private final BooleanSupplier logLibrary;

    private JulBridge(Guard guard, Logs logs, BooleanSupplier logLibrary) {
        this.guard = guard;
        this.logs = logs;
        this.logLibrary = logLibrary;
        // the level is the one the app set on its logger; here, only FITA_LOG_LEVEL
        setLevel(Level.ALL);
    }

    /**
     * Turns the bridge on, and returns how to turn it off. {@code logLibrary}: is a library's log (Logback,
     * Log4j2) on? With it and the JUL bridge to the library at the root, what the app writes through JUL
     * already arrives that way, and is not sent twice.
     */
    static Runnable install(Guard guard, Logs logs, BooleanSupplier logLibrary) {
        Logger root = Logger.getLogger("");
        JulBridge handler = new JulBridge(guard, logs, logLibrary);
        root.addHandler(handler);
        return () -> root.removeHandler(handler);
    }

    @Override
    public void publish(LogRecord record) {
        if (record == null) return;
        guard.run("logging", () -> {
            if (Logs.ours(record.getLoggerName())) return;
            String level = level(record.getLevel());
            // the message is only built if it will be sent; one in JSON may say a level of its own
            boolean json = record.getMessage() != null && record.getMessage().startsWith("{");
            if (!(json || logs.enabled(level)) || (logLibrary.getAsBoolean() && goesToLibrary())) return;
            logs.fromLibrary(level, message(record), null, record.getLoggerName(), record.getMillis(), record.getThrown());
        });
    }

    private static String level(Level level) {
        int n = level == null ? Level.INFO.intValue() : level.intValue();
        if (n >= Level.SEVERE.intValue()) return "error";
        if (n >= Level.WARNING.intValue()) return "warn";
        return n >= Level.INFO.intValue() ? "info" : "debug";
    }

    private static String message(LogRecord record) {
        try {
            return FORMAT.formatMessage(record);
        } catch (Throwable e) {
            return record.getMessage(); // an app parameter that cannot be read: the template is sent
        }
    }

    /**
     * Is the bridge from JUL to the library's log at the root? (the {@code SLF4JBridgeHandler} from
     * {@code jul-to-slf4j} or the {@code Log4jBridgeHandler} from {@code log4j-jul}, which Spring Boot turns on)
     */
    private static boolean goesToLibrary() {
        for (Handler h : Logger.getLogger("").getHandlers()) {
            for (Class<?> k = h.getClass(); k != null && k != Handler.class; k = k.getSuperclass()) {
                String name = k.getName();
                if (name.equals("org.slf4j.bridge.SLF4JBridgeHandler") || name.equals("org.apache.logging.log4j.jul.Log4jBridgeHandler")) {
                    return true;
                }
            }
        }
        return false;
    }

    @Override
    public void flush() {}

    @Override
    public void close() {}
}
