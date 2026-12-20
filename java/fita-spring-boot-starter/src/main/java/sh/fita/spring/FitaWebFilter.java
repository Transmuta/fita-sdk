package sh.fita.spring;

import org.springframework.core.Ordered;
import org.springframework.web.server.ServerWebExchange;
import org.springframework.web.server.WebFilter;
import org.springframework.web.server.WebFilterChain;
import reactor.core.publisher.Mono;

/**
 * Fita's filter on each WebFlux request: it sends to Fita, only once, the error that escapes the request (the
 * one that becomes a 500), and puts the authenticated user in the Reactor context. The user reaches logs, errors
 * and flags through Micrometer's {@code context-propagation}, with
 * {@code spring.reactor.context-propagation=auto}. It does not change the response, nor the order of the rest.
 */
public final class FitaWebFilter implements WebFilter, Ordered {
    private final boolean user;
    private final boolean errors;
    private final FitaUserResolver resolver;

    /** The filter, with the same options as {@link FitaServletFilter}. */
    public FitaWebFilter(boolean user, boolean errors, FitaUserResolver resolver) {
        this.user = user;
        this.errors = errors;
        this.resolver = resolver;
    }

    @Override
    public int getOrder() {
        return FitaServletFilter.ORDER;
    }

    @Override
    public Mono<Void> filter(ServerWebExchange exchange, WebFilterChain chain) {
        Mono<Void> handled = errors ? chain.filter(exchange).doOnError(e -> AppErrors.report(e, "spring.webflux")) : chain.filter(exchange);
        if (!user || !FitaPersonAccessor.AVAILABLE) return handled;
        return exchange.getPrincipal()
                .mapNotNull(principal -> SpringSecurity.userId(principal, resolver))
                .map(id -> FitaPersonAccessor.withPerson(handled, id))
                .defaultIfEmpty(handled)
                .flatMap(m -> m);
    }
}
