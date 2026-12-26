package sh.fita.spring;

import java.time.Duration;
import java.util.Locale;
import org.springframework.boot.context.event.ApplicationEnvironmentPreparedEvent;
import org.springframework.boot.context.properties.bind.Binder;
import org.springframework.context.ApplicationListener;
import org.springframework.core.Ordered;
import org.springframework.core.env.ConfigurableEnvironment;
import org.springframework.util.ClassUtils;
import org.springframework.util.unit.DataSize;
import sh.fita.FitaIntegration;
import sh.fita.FitaOptions;
import sh.fita.RedactOptions;

/**
 * Turns Fita on at the beginning of Spring Boot's startup, right after the app's logging is ready (the
 * {@code LoggingApplicationListener}) and before the context: the startup log, and the error that keeps the
 * app from starting, already go to Fita. It reads {@code application.properties} (and Spring's other sources,
 * with the relaxed name: {@code fita.log-level}, {@code FITA_LOGLEVEL}…); the {@code FITA_*} variables win
 * over everything, as outside Spring. If the app already called {@code Fita.init} before
 * {@code SpringApplication.run}, that one stands.
 */
public final class FitaApplicationListener implements ApplicationListener<ApplicationEnvironmentPreparedEvent>, Ordered {
    /** Called by Spring Boot ({@code spring.factories}). */
    public FitaApplicationListener() {}

    @Override
    public int getOrder() {
        // LoggingApplicationListener is HIGHEST_PRECEDENCE + 20
        return Ordered.HIGHEST_PRECEDENCE + 21;
    }

    @Override
    public void onApplicationEvent(ApplicationEnvironmentPreparedEvent event) {
        try {
            ConfigurableEnvironment env = event.getEnvironment();
            Binder binder = Binder.get(env);
            if (!flag(binder, "fita.enabled", true)) return;
            FitaIntegration.initIfNeeded(options(binder));
            if (flag(binder, "fita.logs", true)) installLogs();
        } catch (Throwable e) {
            // Fita never keeps the app from starting
        }
    }

    static FitaOptions options(Binder binder) {
        // what nobody set is null, as in empty options
        FitaOptions o = new FitaOptions()
                .key(text(binder, "fita.key"))
                .host(text(binder, "fita.host"))
                .region(text(binder, "fita.region"))
                .service(text(binder, "fita.service"))
                .env(text(binder, "fita.env"))
                .release(text(binder, "fita.release"))
                .logLevel(text(binder, "fita.log-level"))
                .metrics(text(binder, "fita.metrics"))
                .julBridge(flag(binder, "fita.jul", true))
                .breadcrumbs(flag(binder, "fita.breadcrumbs", true))
                .breadcrumbsFullPaths(flag(binder, "fita.breadcrumbs-full-paths", false))
                .traceRoutine(flag(binder, "fita.trace-routine", false))
                .ignoreStaticAssets(flag(binder, "fita.ignore-static-assets", true))
                .ignoreErrors(list(binder, "fita.ignore-errors"))
                .keepProperties(list(binder, "fita.keep-properties"))
                .ignorePaths(list(binder, "fita.ignore-paths"))
                .tracePropagationTargets(list(binder, "fita.trace-propagation-targets"))
                .flagsInterval(value(binder, "fita.flags-interval", Duration.class))
                .redact(new RedactOptions().fields(list(binder, "fita.redact-fields")).allow(list(binder, "fita.redact-allow")));
        DataSize buffer = value(binder, "fita.buffer-bytes", DataSize.class);
        if (buffer != null) o.bufferBytes(buffer.toBytes());
        Integer burst = value(binder, "fita.burst-max", Integer.class);
        Duration period = value(binder, "fita.burst-period", Duration.class);
        if (burst != null || period != null) o.burst(burst == null ? 10_000 : burst, period == null ? Duration.ofSeconds(5) : period);
        // the orchestrator's probe and the metrics scrape, in Actuator's paths
        String actuator = text(binder, "management.endpoints.web.base-path");
        String base = actuator == null ? "/actuator" : actuator.equals("/") ? "" : actuator;
        o.ignorePaths(base + "/health", base + "/prometheus");
        // Spring's app name comes after OTEL_SERVICE_NAME, like the package name
        if (text(binder, "fita.service") == null && empty(System.getenv("OTEL_SERVICE_NAME"))) {
            o.service(text(binder, "spring.application.name"));
        }
        Double rate = value(binder, "fita.sample-rate", Double.class);
        if (rate != null) o.sampleRate(rate);
        return o;
    }

    /** Fita's appender in the app's Logback or Log4j2, whichever is on. */
    static void installLogs() {
        ClassLoader loader = FitaApplicationListener.class.getClassLoader();
        try {
            if (ClassUtils.isPresent("ch.qos.logback.classic.LoggerContext", loader)) sh.fita.logback.FitaAppender.install();
        } catch (Throwable e) {
            // without Logback
        }
        try {
            if (ClassUtils.isPresent("org.apache.logging.log4j.core.LoggerContext", loader)) sh.fita.log4j2.FitaAppender.install();
        } catch (Throwable e) {
            // without Log4j2
        }
    }

    static String text(Binder binder, String name) {
        try {
            String v = binder.bind(name, String.class).orElse(null);
            return empty(v) ? null : v.trim();
        } catch (Throwable e) {
            // a ${FITA_KEY} without the variable, for example
            return null;
        }
    }

    private static <T> T value(Binder binder, String name, Class<T> type) {
        try {
            return binder.bind(name, type).orElse(null);
        } catch (Throwable e) {
            System.err.println("[fita] " + name + " is not a valid " + type.getSimpleName().toLowerCase(Locale.ROOT) + ", and was ignored.");
            return null;
        }
    }

    // separated by commas, or a list in YAML
    private static String[] list(Binder binder, String name) {
        String[] v = value(binder, name, String[].class);
        return v == null ? new String[0] : v;
    }

    static boolean flag(Binder binder, String name, boolean fallback) {
        String v = text(binder, name);
        return v == null ? fallback : !v.equalsIgnoreCase("false");
    }

    private static boolean empty(String s) {
        return s == null || s.trim().isEmpty();
    }
}
