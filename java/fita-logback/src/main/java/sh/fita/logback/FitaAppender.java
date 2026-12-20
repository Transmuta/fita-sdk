package sh.fita.logback;

import ch.qos.logback.classic.Level;
import ch.qos.logback.classic.Logger;
import ch.qos.logback.classic.LoggerContext;
import ch.qos.logback.classic.spi.ILoggingEvent;
import ch.qos.logback.classic.spi.IThrowableProxy;
import ch.qos.logback.classic.spi.LoggerContextListener;
import ch.qos.logback.classic.spi.ThrowableProxy;
import ch.qos.logback.core.Appender;
import ch.qos.logback.core.UnsynchronizedAppenderBase;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.atomic.AtomicInteger;
import org.slf4j.ILoggerFactory;
import org.slf4j.LoggerFactory;
import org.slf4j.event.KeyValuePair;
import sh.fita.FitaIntegration;

/**
 * Fita's Logback appender: what the app writes through SLF4J (and through Logback itself) also goes to
 * Fita, with the level, the name of whoever wrote it ({@code logger}), the MDC and the SLF4J 2 pairs
 * ({@code log.atInfo().addKeyValue("order", id)}) as fields, the error and, inside
 * {@code Fita.withUser}, the user and the variant of each flag. The SDK has to be on
 * ({@code Fita.init}); before that, nothing is sent.
 *
 * <pre>{@code
 * <appender name="FITA" class="sh.fita.logback.FitaAppender"/>
 * <root level="INFO">
 *   <appender-ref ref="CONSOLE"/>
 *   <appender-ref ref="FITA"/>
 * </root>
 * }</pre>
 *
 * <p>Or, without XML, {@link #install()} in {@code main}, after {@code Fita.init}. The level is
 * Logback's and, after it, {@code FITA_LOG_LEVEL}. What the SDK itself writes does not go back to Fita,
 * and what the app writes through {@code java.util.logging} with the {@code jul-to-slf4j} bridge arrives
 * only once (through here). Do not put it behind an {@code AsyncAppender}: this one already does not wait
 * for the network, and on the {@code AsyncAppender} thread the user and the trace of whoever wrote are lost.
 *
 * <p>Nothing here takes the app's log down.
 */
public class FitaAppender extends UnsynchronizedAppenderBase<ILoggingEvent> {
    /** The name of the appender that {@link #install()} adds. */
    public static final String NAME = "FITA";

    // the appenders from the app's XML: with one of them on, the one from install() stays quiet, so nothing is sent twice
    private static final AtomicInteger CONFIGURED = new AtomicInteger();

    // the lock for install and for coming back after a reset
    private static final Object LOCK = new Object();

    private boolean mdc = true;
    private boolean installed;
    private boolean counted;

    /** An appender for Logback's XML. */
    public FitaAppender() {}

    /** Whether the MDC is sent as fields (in the XML, {@code <mdc>false</mdc>}). Default: yes. */
    public void setMdc(boolean mdc) {
        this.mdc = mdc;
    }

    @Override
    public void start() {
        if (isStarted()) return;
        super.start();
        try {
            FitaIntegration.logLibrary(true);
            counted = true;
            if (!installed) CONFIGURED.incrementAndGet();
        } catch (Throwable e) {
            // never takes the app's log down
        }
    }

    @Override
    public void stop() {
        if (!isStarted()) return;
        super.stop();
        try {
            if (counted) FitaIntegration.logLibrary(false);
            counted = false;
            if (!installed) CONFIGURED.decrementAndGet();
        } catch (Throwable e) {
            // same here
        }
    }

    @Override
    protected void append(ILoggingEvent event) {
        try {
            if (event == null || (installed && CONFIGURED.get() > 0)) return;
            String level = level(event.getLevel());
            if (level == null) return;
            Map<String, Object> fields = new LinkedHashMap<>();
            if (mdc) {
                Map<String, String> m = event.getMDCPropertyMap();
                if (m != null) fields.putAll(m);
            }
            List<KeyValuePair> pairs = event.getKeyValuePairs();
            if (pairs != null) {
                for (KeyValuePair kv : pairs) if (kv != null && kv.key != null) fields.put(kv.key, kv.value);
            }
            Throwable thrown = null;
            IThrowableProxy proxy = event.getThrowableProxy();
            if (proxy instanceof ThrowableProxy) thrown = ((ThrowableProxy) proxy).getThrowable();
            FitaIntegration.log(level, event.getFormattedMessage(), fields, event.getLoggerName(), event.getTimeStamp(), thrown);
        } catch (Throwable e) {
            // never takes the app's log down
        }
    }

    static String level(Level level) {
        if (level == null || level.toInt() == Level.OFF_INT) return null;
        int n = level.toInt();
        if (n >= Level.ERROR_INT) return "error";
        if (n >= Level.WARN_INT) return "warn";
        return n >= Level.INFO_INT ? "info" : "debug";
    }

    /**
     * Puts Fita's appender at the root of the app's Logback, if it is not in any logger yet (the app's XML may
     * already have one). It comes back on its own after a Logback reconfiguration (Spring Boot's, the one from
     * {@code scan}). {@code true} if it was added now; {@code false} if the app's SLF4J is not Logback, or if it
     * was already there.
     */
    public static boolean install() {
        try {
            ILoggerFactory factory = LoggerFactory.getILoggerFactory();
            if (!(factory instanceof LoggerContext)) return false;
            LoggerContext context = (LoggerContext) factory;
            synchronized (LOCK) {
                boolean listening = false;
                for (LoggerContextListener l : context.getCopyOfListenerList()) listening |= l instanceof Reinstall;
                if (!listening) context.addListener(new Reinstall());
                return attach(context);
            }
        } catch (Throwable e) {
            return false;
        }
    }

    private static boolean attach(LoggerContext context) {
        for (Logger logger : context.getLoggerList()) {
            for (Iterator<Appender<ILoggingEvent>> it = logger.iteratorForAppenders(); it.hasNext(); ) {
                if (it.next() instanceof FitaAppender) return false;
            }
        }
        FitaAppender appender = new FitaAppender();
        appender.installed = true;
        appender.setContext(context);
        appender.setName(NAME);
        appender.start();
        context.getLogger(Logger.ROOT_LOGGER_NAME).addAppender(appender);
        return true;
    }

    /** Puts the appender back when Logback is reconfigured (a reset removes them all). */
    static final class Reinstall implements LoggerContextListener {
        @Override
        public boolean isResetResistant() {
            return true;
        }

        @Override
        public void onStart(LoggerContext context) {}

        @Override
        public void onReset(LoggerContext context) {
            try {
                synchronized (LOCK) {
                    attach(context);
                }
            } catch (Throwable e) {
                // same here
            }
        }

        @Override
        public void onStop(LoggerContext context) {}

        @Override
        public void onLevelChange(Logger logger, Level level) {}
    }
}
