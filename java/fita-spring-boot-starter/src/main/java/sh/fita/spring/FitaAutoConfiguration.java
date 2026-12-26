package sh.fita.spring;

import org.springframework.beans.factory.ObjectProvider;
import org.springframework.boot.autoconfigure.AutoConfiguration;
import org.springframework.boot.autoconfigure.condition.ConditionalOnClass;
import org.springframework.boot.autoconfigure.condition.ConditionalOnMissingBean;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.boot.autoconfigure.condition.ConditionalOnWebApplication;
import org.springframework.boot.context.properties.bind.Binder;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.core.env.Environment;
import org.springframework.core.task.TaskDecorator;
import sh.fita.Fita;

/**
 * Fita in Spring Boot. The SDK turns on earlier, in {@link FitaApplicationListener}; here come:
 *
 * <ul>
 *   <li>in Spring MVC, {@link FitaServletFilter} and {@link FitaExceptionResolver}: the Spring Security
 *       user on each request ({@code fita.user}) and the error that becomes a 5xx, only once
 *       ({@code fita.errors});
 *   <li>in WebFlux, {@link FitaWebFilter};
 *   <li>the duration of each request, by the route template: {@link FitaRequestFilter} in Spring MVC and
 *       {@link FitaRequestWebFilter} in WebFlux ({@code fita.metrics});
 *   <li>the calls the app makes with {@code RestTemplate}, {@code RestClient} and {@code WebClient}, as steps of the
 *       request that go with its error, and the error of a {@code @Scheduled} method: {@link FitaObservations};
 *   <li>the {@code TaskDecorator} that carries the user to {@code @Async} and Spring's executor, if the app
 *       does not have one;
 *   <li>with {@code sh.fita:fita-tracing} in the app, Fita's processor as a bean: Spring Boot puts it in the
 *       {@code SdkTracerProvider} it builds (Micrometer Tracing's with OpenTelemetry), and there is only one
 *       OpenTelemetry ({@code fita.tracing}). The {@code traceparent} of the app's calls goes only to
 *       {@code fita.trace-propagation-targets}.
 * </ul>
 *
 * <p>{@code fita.enabled=false} turns everything off.
 */
@AutoConfiguration
@ConditionalOnProperty(prefix = "fita", name = "enabled", havingValue = "true", matchIfMissing = true)
public class FitaAutoConfiguration {
    /** Created by Spring. */
    public FitaAutoConfiguration() {}

    /** {@code @Async} and Spring's executor carry the user of whoever submitted the task. */
    @Bean
    @ConditionalOnMissingBean(TaskDecorator.class)
    public TaskDecorator fitaTaskDecorator() {
        return Fita::wrap;
    }

    /** The app's outgoing calls and its scheduled methods. */
    @Configuration(proxyBeanMethods = false)
    @ConditionalOnClass(name = {"io.micrometer.observation.ObservationHandler", "org.springframework.http.client.observation.ClientRequestObservationContext"})
    static class Observed {
        @Bean
        static FitaObservations fitaObservations(ObjectProvider<io.micrometer.observation.ObservationRegistry> app) {
            return new FitaObservations(app);
        }
    }

    /** Spring MVC. */
    @Configuration(proxyBeanMethods = false)
    @ConditionalOnWebApplication(type = ConditionalOnWebApplication.Type.SERVLET)
    @ConditionalOnClass(name = {"jakarta.servlet.Filter", "org.springframework.web.servlet.HandlerExceptionResolver"})
    static class Servlet {
        @Bean
        @ConditionalOnMissingBean
        FitaRequestFilter fitaRequestFilter() {
            return new FitaRequestFilter();
        }

        @Bean
        @ConditionalOnMissingBean
        FitaServletFilter fitaServletFilter(Environment env, ObjectProvider<FitaUserResolver> users) {
            Binder b = Binder.get(env);
            return new FitaServletFilter(FitaApplicationListener.flag(b, "fita.user", true),
                    FitaApplicationListener.flag(b, "fita.errors", true), users.getIfUnique());
        }

        @Bean
        @ConditionalOnMissingBean
        @ConditionalOnProperty(prefix = "fita", name = "errors", havingValue = "true", matchIfMissing = true)
        FitaExceptionResolver fitaExceptionResolver() {
            return new FitaExceptionResolver();
        }
    }

    /** WebFlux. */
    @Configuration(proxyBeanMethods = false)
    @ConditionalOnWebApplication(type = ConditionalOnWebApplication.Type.REACTIVE)
    @ConditionalOnClass(name = "org.springframework.web.server.WebFilter")
    static class Reactive {
        @Bean
        @ConditionalOnMissingBean
        FitaRequestWebFilter fitaRequestWebFilter() {
            return new FitaRequestWebFilter();
        }

        @Bean
        @ConditionalOnMissingBean
        FitaWebFilter fitaWebFilter(Environment env, ObjectProvider<FitaUserResolver> users) {
            Binder b = Binder.get(env);
            return new FitaWebFilter(FitaApplicationListener.flag(b, "fita.user", true),
                    FitaApplicationListener.flag(b, "fita.errors", true), users.getIfUnique());
        }
    }

    /** Traces, with {@code sh.fita:fita-tracing} and the app's OpenTelemetry. */
    @Configuration(proxyBeanMethods = false)
    @ConditionalOnClass(name = {"sh.fita.tracing.FitaTracing", "io.opentelemetry.sdk.trace.SpanProcessor"})
    @ConditionalOnProperty(prefix = "fita", name = "tracing", havingValue = "true", matchIfMissing = true)
    static class Tracing {
        @Bean
        @ConditionalOnMissingBean(name = "fitaSpanProcessor")
        io.opentelemetry.sdk.trace.SpanProcessor fitaSpanProcessor() {
            return sh.fita.tracing.FitaTracing.spanProcessor();
        }

        /** The app's propagator, only to its own services, and the app's OpenTelemetry for {@code Fita.span}. */
        @Bean
        static FitaPropagation fitaPropagation() {
            return new FitaPropagation();
        }
    }
}
