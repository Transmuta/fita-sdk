package sh.fita.spring;

import java.util.concurrent.atomic.AtomicBoolean;
import org.springframework.core.Ordered;
import org.springframework.http.HttpStatusCode;
import org.springframework.http.server.reactive.ServerHttpResponse;
import org.springframework.web.reactive.HandlerMapping;
import org.springframework.web.server.ServerWebExchange;
import org.springframework.web.server.WebFilter;
import org.springframework.web.server.WebFilterChain;
import reactor.core.publisher.Mono;
import reactor.core.publisher.SignalType;
import sh.fita.FitaIntegration;

/**
 * Opens each WebFlux request in Fita and measures it ({@code http.server.request.duration}), as
 * {@link FitaRequestFilter} does in Spring MVC. The request goes in the Reactor context, and reaches the threads
 * through {@link FitaPersonAccessor}. It does not change the response.
 */
public final class FitaRequestWebFilter implements WebFilter, Ordered {
    /** The exchange attribute with the request, for the error that ends it. */
    static final String REQUEST = FitaRequestWebFilter.class.getName() + ".REQUEST";

    /** The filter; the starter creates one. */
    public FitaRequestWebFilter() {}

    @Override
    public int getOrder() {
        return Ordered.HIGHEST_PRECEDENCE;
    }

    @Override
    public Mono<Void> filter(ServerWebExchange exchange, WebFilterChain chain) {
        if (!FitaIntegration.active()) return chain.filter(exchange);
        return Mono.defer(() -> {
            Mono<Void> handled = chain.filter(exchange);
            try {
                String method = exchange.getRequest().getMethod().name();
                String path = exchange.getRequest().getPath().pathWithinApplication().value();
                Object request = FitaIntegration.newRequest(method, path, exchange.getRequest().getHeaders().getFirst("user-agent"), () -> route(exchange));
                exchange.getAttributes().put(REQUEST, request);
                if (FitaIntegration.measuresRequests() && !FitaIntegration.isRoutine(method, path)) {
                    handled = handled.doFinally(new Measure(exchange)::ended);
                }
                return handled.contextWrite(context -> context.put(FitaPersonAccessor.KEY, request));
            } catch (Throwable e) {
                // neither the request nor the measurement reaches the app
                return handled;
            }
        });
    }

    /** The template of the route the request found, or {@code null}. */
    static String route(ServerWebExchange exchange) {
        Object pattern = exchange.getAttribute(HandlerMapping.BEST_MATCHING_PATTERN_ATTRIBUTE);
        return Routes.of(exchange.getRequest().getPath().contextPath().value(), pattern == null ? null : pattern.toString());
    }

    private static final class Measure {
        private final long started = System.nanoTime();
        private final AtomicBoolean done = new AtomicBoolean();
        private final ServerWebExchange exchange;
        private final String method;
        private volatile Integer status; // that of the response that started going out
        private volatile boolean failed;

        Measure(ServerWebExchange exchange) {
            this.exchange = exchange;
            this.method = exchange.getRequest().getMethod().name();
            // The status is read at the moment the response starts going out: after it ends, Tomcat may have already
            // given the same object to another request.
            ServerHttpResponse response = exchange.getResponse();
            response.beforeCommit(() -> Mono.fromRunnable(() -> committed(response)));
        }

        private void committed(ServerHttpResponse response) {
            try {
                HttpStatusCode code = response.getStatusCode();
                status = code == null ? 200 : code.value();
            } catch (Throwable e) {
                // the measurement never reaches the app
            }
            if (failed) record();
        }

        void ended(SignalType signal) {
            // what chooses the error's status is the app's handler or Spring's, after this: the measurement waits
            // for its response to start going out
            failed = signal == SignalType.ON_ERROR;
            if (!failed || status != null) record();
        }

        // without a status: the caller gave up before the response started
        private void record() {
            if (!done.compareAndSet(false, true)) return;
            try {
                FitaIntegration.request(method, route(exchange), status, (System.nanoTime() - started) / 1e9);
            } catch (Throwable e) {
                // same here
            }
        }
    }
}
