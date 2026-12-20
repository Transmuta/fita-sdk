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
 * Measures each WebFlux request ({@code http.server.request.duration}), as {@link FitaRequestFilter} does in
 * Spring MVC. It does not change the response.
 */
public final class FitaRequestWebFilter implements WebFilter, Ordered {
    /** The filter; the starter creates one. */
    public FitaRequestWebFilter() {}

    @Override
    public int getOrder() {
        return Ordered.HIGHEST_PRECEDENCE;
    }

    @Override
    public Mono<Void> filter(ServerWebExchange exchange, WebFilterChain chain) {
        if (!FitaIntegration.measuresRequests()) return chain.filter(exchange);
        return Mono.defer(() -> {
            Measure measure;
            try {
                measure = new Measure(exchange);
            } catch (Throwable e) {
                // the measurement never reaches the app
                return chain.filter(exchange);
            }
            return chain.filter(exchange).doFinally(measure::ended);
        });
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
                Object pattern = exchange.getAttribute(HandlerMapping.BEST_MATCHING_PATTERN_ATTRIBUTE);
                String route = Routes.of(exchange.getRequest().getPath().contextPath().value(), pattern == null ? null : pattern.toString());
                FitaIntegration.request(method, route, status, (System.nanoTime() - started) / 1e9);
            } catch (Throwable e) {
                // same here
            }
        }
    }
}
