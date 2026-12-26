package sh.fita.spring;

import io.opentelemetry.api.OpenTelemetry;
import io.opentelemetry.context.propagation.ContextPropagators;
import org.springframework.beans.factory.config.BeanPostProcessor;
import sh.fita.tracing.FitaTracing;

/**
 * Puts {@link FitaTracing#propagator} around the propagators of the OpenTelemetry Spring Boot builds: the
 * {@code traceparent} of the app's HTTP calls goes only to {@code fita.trace-propagation-targets}.
 */
final class FitaPropagation implements BeanPostProcessor {
    @Override
    public Object postProcessAfterInitialization(Object bean, String name) {
        try {
            if (bean instanceof ContextPropagators app) return ContextPropagators.create(FitaTracing.propagator(app.getTextMapPropagator()));
            if (bean instanceof OpenTelemetry app) FitaTracing.use(app);
        } catch (Throwable e) {
            // the app's stays as it was
        }
        return bean;
    }
}
