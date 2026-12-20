package sh.fita.log4j2;

import java.beans.PropertyChangeListener;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.concurrent.atomic.AtomicInteger;
import org.apache.logging.log4j.Level;
import org.apache.logging.log4j.LogManager;
import org.apache.logging.log4j.core.Appender;
import org.apache.logging.log4j.core.Core;
import org.apache.logging.log4j.core.Filter;
import org.apache.logging.log4j.core.LogEvent;
import org.apache.logging.log4j.core.LoggerContext;
import org.apache.logging.log4j.core.appender.AbstractAppender;
import org.apache.logging.log4j.core.config.Configuration;
import org.apache.logging.log4j.core.config.LoggerConfig;
import org.apache.logging.log4j.core.config.Property;
import org.apache.logging.log4j.core.config.plugins.Plugin;
import org.apache.logging.log4j.core.config.plugins.PluginAttribute;
import org.apache.logging.log4j.core.config.plugins.PluginElement;
import org.apache.logging.log4j.core.config.plugins.PluginFactory;
import org.apache.logging.log4j.message.MapMessage;
import org.apache.logging.log4j.message.Message;
import sh.fita.FitaIntegration;

/**
 * Fita's Log4j2 appender: what the app writes through Log4j2 (and through SLF4J, with
 * {@code log4j-slf4j2-impl}) also goes to Fita, with the level, the name of whoever wrote it
 * ({@code logger}), the {@code ThreadContext} and the fields of a {@code MapMessage}, the error and, inside
 * {@code Fita.withUser}, the user and the variant of each flag. The SDK has to be on
 * ({@code Fita.init}); before that, nothing is sent.
 *
 * <pre>{@code
 * <Appenders>
 *   <Fita name="FITA"/>
 * </Appenders>
 * <Loggers>
 *   <Root level="info">
 *     <AppenderRef ref="FITA"/>
 *   </Root>
 * </Loggers>
 * }</pre>
 *
 * <p>Or, without XML, {@link #install()} in {@code main}, after {@code Fita.init}. The level is Log4j2's
 * and, after it, {@code FITA_LOG_LEVEL}. What the SDK itself writes does not go back to Fita, and what the
 * app writes through {@code java.util.logging} with {@code Log4jBridgeHandler} arrives only once (through
 * here). With Log4j2's asynchronous loggers, the log is written on another thread, and the user and the trace
 * of whoever wrote are lost: use the synchronous loggers with Fita.
 *
 * <p>Nothing here takes the app's log down.
 */
@Plugin(name = "Fita", category = Core.CATEGORY_NAME, elementType = Appender.ELEMENT_TYPE, printObject = true)
public final class FitaAppender extends AbstractAppender {
    /** The name of the appender that {@link #install()} adds. */
    public static final String NAME = "FITA";

    private static final AtomicInteger CONFIGURED = new AtomicInteger();
    private static final Object LOCK = new Object();
    private static volatile boolean listening;

    private final boolean installed;
    private boolean counted;

    private FitaAppender(String name, Filter filter, boolean installed) {
        super(name, filter, null, true, Property.EMPTY_ARRAY);
        this.installed = installed;
    }

    /** The {@code <Fita name="..."/>} of log4j2.xml. */
    @PluginFactory
    public static FitaAppender createAppender(@PluginAttribute("name") String name, @PluginElement("Filter") Filter filter) {
        return new FitaAppender(name == null || name.isEmpty() ? NAME : name, filter, false);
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
    public void append(LogEvent event) {
        try {
            if (event == null || (installed && CONFIGURED.get() > 0)) return;
            String level = level(event.getLevel());
            if (level == null) return;
            Map<String, Object> fields = new LinkedHashMap<>();
            if (event.getContextData() != null) fields.putAll(event.getContextData().toMap());
            Message message = event.getMessage();
            if (message instanceof MapMessage) fields.putAll(((MapMessage<?, ?>) message).getData());
            FitaIntegration.log(level, text(message), fields, event.getLoggerName(), event.getTimeMillis(), event.getThrown());
        } catch (Throwable e) {
            // never takes the app's log down
        }
    }

    private static String text(Message message) {
        if (message == null) return "";
        try {
            // the MapMessage's fields are already sent apart: if it has a message of its own, it is only that
            String own = message instanceof MapMessage ? ((MapMessage<?, ?>) message).getFormat() : null;
            return own == null || own.isEmpty() ? message.getFormattedMessage() : own;
        } catch (Throwable e) {
            return "[unreadable]"; // an app object that cannot be read: the log is sent, with the fields
        }
    }

    static String level(Level level) {
        if (level == null || level.equals(Level.OFF)) return null;
        if (level.isMoreSpecificThan(Level.ERROR)) return "error";
        if (level.isMoreSpecificThan(Level.WARN)) return "warn";
        if (level.isMoreSpecificThan(Level.INFO)) return "info";
        return "debug";
    }

    /**
     * Puts Fita's appender at the root of the app's Log4j2, if the configuration does not have one yet (the
     * app's log4j2.xml may already have it). It comes back on its own when Log4j2 changes configuration (Spring
     * Boot's, {@code monitorInterval}). {@code true} if it was added now; {@code false} if the app's Log4j2 is
     * not {@code log4j-core}, or if it was already there.
     */
    public static boolean install() {
        try {
            Object ctx = LogManager.getContext(false);
            if (!(ctx instanceof LoggerContext)) return false;
            LoggerContext context = (LoggerContext) ctx;
            synchronized (LOCK) {
                if (!listening) {
                    listening = true;
                    PropertyChangeListener again = evt -> {
                        if (LoggerContext.PROPERTY_CONFIG.equals(evt.getPropertyName())) {
                            try {
                                synchronized (LOCK) {
                                    attach(context);
                                }
                            } catch (Throwable e) {
                                // same here
                            }
                        }
                    };
                    context.addPropertyChangeListener(again);
                }
                return attach(context);
            }
        } catch (Throwable e) {
            return false;
        }
    }

    private static boolean attach(LoggerContext context) {
        Configuration config = context.getConfiguration();
        for (Appender a : config.getAppenders().values()) if (a instanceof FitaAppender) return false;
        for (LoggerConfig lc : config.getLoggers().values()) {
            for (Appender a : lc.getAppenders().values()) if (a instanceof FitaAppender) return false;
        }
        FitaAppender appender = new FitaAppender(NAME, null, true);
        appender.start();
        config.addAppender(appender);
        config.getRootLogger().addAppender(appender, null, null);
        context.updateLoggers();
        return true;
    }
}
