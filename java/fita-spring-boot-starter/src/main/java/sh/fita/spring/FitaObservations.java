package sh.fita.spring;

import io.micrometer.observation.Observation;
import io.micrometer.observation.ObservationHandler;
import io.micrometer.observation.ObservationRegistry;
import java.net.URI;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.beans.factory.config.BeanPostProcessor;
import org.springframework.http.client.observation.ClientRequestObservationContext;
import org.springframework.scheduling.annotation.SchedulingConfigurer;
import org.springframework.scheduling.config.ScheduledTaskRegistrar;
import org.springframework.scheduling.support.ScheduledTaskObservationContext;
import org.springframework.util.ClassUtils;
import org.springframework.web.client.RestClient;
import org.springframework.web.client.RestTemplate;
import org.springframework.web.reactive.function.client.ClientRequest;
import org.springframework.web.reactive.function.client.ClientResponse;
import org.springframework.web.reactive.function.client.ExchangeFunction;
import org.springframework.web.reactive.function.client.WebClient;
import reactor.core.publisher.Mono;
import sh.fita.FitaIntegration;

/**
 * What Spring says of itself through Micrometer's Observation, without anything changing in the call: the requests of
 * {@code RestTemplate} and {@code RestClient} ({@code WebClient} by a filter), which become the steps of the request, and the
 * {@code @Scheduled} methods, each run a request of its own, with the error that escapes sent as unhandled.
 *
 * <p>With Actuator, Spring Boot puts this handler in the app's {@code ObservationRegistry}, and its registry in the
 * clients it builds. The other {@code RestTemplate} beans, and the builders of an app without a registry, get one with
 * only this handler.
 */
final class FitaObservations implements ObservationHandler<Observation.Context>, BeanPostProcessor, SchedulingConfigurer {
    private static final boolean REACTIVE = ClassUtils.isPresent("org.springframework.web.reactive.function.client.WebClient",
            FitaObservations.class.getClassLoader());
    private static final String CALL = "sh.fita.call";
    private static final String MAKING = "sh.fita.making";
    private static final String BEFORE = "sh.fita.before";
    private static final String RUN = "sh.fita.run";

    private final ObjectProvider<ObservationRegistry> app;
    private final ObservationRegistry own = ObservationRegistry.create();

    FitaObservations(ObjectProvider<ObservationRegistry> app) {
        this.app = app;
        own.observationConfig().observationHandler(this);
    }

    @Override
    public boolean supportsContext(Observation.Context context) {
        return context instanceof ClientRequestObservationContext || context instanceof ScheduledTaskObservationContext;
    }

    @Override
    public void onStart(Observation.Context context) {
        try {
            if (context instanceof ClientRequestObservationContext) context.put(CALL, FitaIntegration.outgoing());
        } catch (Throwable e) {
            // the step is lost, and the app's call is not
        }
    }

    // while the call is made on this thread, a span the javaagent opens in it is not another step
    @Override
    public void onScopeOpened(Observation.Context context) {
        try {
            if (context instanceof ScheduledTaskObservationContext) {
                Object before = FitaIntegration.openRequest(null, null, null, null);
                context.put(BEFORE, new Object[] {before});
                context.put(RUN, FitaIntegration.person());
            } else if (context.get(CALL) instanceof FitaIntegration.Outgoing call) {
                context.put(MAKING, call.making());
            }
        } catch (Throwable e) {
            // same here
        }
    }

    @Override
    public void onScopeClosed(Observation.Context context) {
        try {
            if (context.remove(BEFORE) instanceof Object[] before) FitaIntegration.leave(before[0]);
            if (context.remove(MAKING) instanceof FitaIntegration.Seen making) making.close();
        } catch (Throwable e) {
            // same here
        }
    }

    @Override
    public void onError(Observation.Context context) {
        if (!(context instanceof ScheduledTaskObservationContext)) return;
        // Micrometer closes the scope before telling of the error: the run comes back for it
        Object previous = FitaIntegration.enter(context.get(RUN));
        try {
            FitaIntegration.captureUnhandled(context.getError(), "spring.scheduled");
        } finally {
            FitaIntegration.leave(previous);
        }
    }

    @Override
    public void onStop(Observation.Context context) {
        try {
            if (!(context instanceof ClientRequestObservationContext made) || made.getCarrier() == null) return;
            if (!(context.get(CALL) instanceof FitaIntegration.Outgoing call)) return;
            Integer status = made.getResponse() == null ? null : (Integer) made.getResponse().getStatusCode().value();
            URI uri = made.getCarrier().getURI();
            call.ended(made.getCarrier().getMethod().name(), uri == null ? null : uri.toString(), status);
        } catch (Throwable e) {
            // same here
        }
    }

    @Override
    public void configureTasks(ScheduledTaskRegistrar registrar) {
        try {
            if (app.getIfAvailable() == null) registrar.setObservationRegistry(own);
        } catch (Throwable e) {
            // the errors stay in the log
        }
    }

    @Override
    public Object postProcessAfterInitialization(Object bean, String name) {
        try {
            if (bean instanceof RestTemplate client) {
                if (client.getObservationRegistry().isNoop()) client.setObservationRegistry(own);
            } else if (bean instanceof RestClient.Builder builder) {
                if (app.getIfAvailable() == null) builder.observationRegistry(own);
            } else if (REACTIVE) {
                Reactive.watch(bean);
            }
        } catch (Throwable e) {
            // the client stays as the app made it
        }
        return bean;
    }

    /**
     * WebClient, only loaded with WebFlux in the app. Its observation ends after the error of the call has reached the
     * app, when the step would be late: here it is a filter, which sees the status first.
     */
    private static final class Reactive {
        // the javaagent makes the call's span on Netty's thread, and the step comes from it
        private static final boolean AGENT = ClassUtils.isPresent("io.opentelemetry.javaagent.OpenTelemetryAgent", ClassLoader.getSystemClassLoader());

        static void watch(Object bean) {
            if (!AGENT && bean instanceof WebClient.Builder builder) builder.filter(Reactive::call);
        }

        private static Mono<ClientResponse> call(ClientRequest request, ExchangeFunction next) {
            return Mono.defer(() -> {
                FitaIntegration.Outgoing call = FitaIntegration.outgoing();
                String method = request.method().name();
                String url = request.url().toString();
                return next.exchange(request)
                        .doOnNext(response -> call.ended(method, url, response.statusCode().value()))
                        .doOnError(error -> call.ended(method, url, null));
            });
        }
    }
}
