package sh.fita.spring;

import java.time.Duration;
import java.util.Map;
import java.util.function.Function;
import org.reactivestreams.Publisher;
import reactor.core.publisher.Flux;
import reactor.core.publisher.Mono;
import sh.fita.Fita;
import sh.fita.FitaIntegration;
import sh.fita.HeartbeatStatus;

/**
 * {@code withUser}, {@code withFields}, {@code span} and {@code withHeartbeat} for a {@code Mono} or a {@code Flux}, which
 * only run when someone subscribes: {@code Fita.withUser(id, () -> mono)} would end before it starts.
 *
 * <pre>{@code
 * return FitaReactor.withFields(Map.of("order", id), charge(id));
 * }</pre>
 *
 * <p>Nothing here subscribes: each function gives back another publisher, and what it adds happens in each subscription.
 * The user and the fields reach the threads through Micrometer's {@code context-propagation}
 * ({@code spring.reactor.context-propagation=auto}).
 */
public final class FitaReactor {
    private FitaReactor() {}

    /** The {@code Mono} as the user {@code id}, with their traits ({@link Fita#withUser(String, Map, Runnable)}) or {@code null}. */
    public static <T> Mono<T> withUser(String id, Map<String, ?> traits, Mono<T> body) {
        Object person = FitaIntegration.personFor(id, traits);
        return person == null ? body : in(carried -> FitaIntegration.with(carried, person), body);
    }

    /** The {@code Flux} as the user {@code id}. */
    public static <T> Flux<T> withUser(String id, Map<String, ?> traits, Flux<T> body) {
        Object person = FitaIntegration.personFor(id, traits);
        return person == null ? body : in(carried -> FitaIntegration.with(carried, person), body);
    }

    /** The {@code Mono} with these fields in every log and error inside. */
    public static <T> Mono<T> withFields(Map<String, ?> fields, Mono<T> body) {
        return in(carried -> FitaIntegration.withFields(carried, fields), body);
    }

    /** The {@code Flux} with these fields in every log and error inside. */
    public static <T> Flux<T> withFields(Map<String, ?> fields, Flux<T> body) {
        return in(carried -> FitaIntegration.withFields(carried, fields), body);
    }

    private static <T> Mono<T> in(Function<Object, Object> inside, Mono<T> body) {
        return Mono.deferContextual(around -> {
            Object state = inside.apply(around.getOrDefault(FitaPersonAccessor.KEY, FitaIntegration.person()));
            return body.doOnError(e -> remember(state, e)).contextWrite(context -> context.put(FitaPersonAccessor.KEY, state));
        });
    }

    private static <T> Flux<T> in(Function<Object, Object> inside, Flux<T> body) {
        return Flux.deferContextual(around -> {
            Object state = inside.apply(around.getOrDefault(FitaPersonAccessor.KEY, FitaIntegration.person()));
            return body.doOnError(e -> remember(state, e)).contextWrite(context -> context.put(FitaPersonAccessor.KEY, state));
        });
    }

    private static void remember(Object state, Throwable error) {
        Object previous = FitaIntegration.enter(state);
        try {
            FitaIntegration.remember(error);
        } finally {
            FitaIntegration.leave(previous);
        }
    }

    /** The {@code Mono} inside a span, from the subscription to its end. {@code attributes}: or {@code null}. */
    public static <T> Mono<T> span(String name, Map<String, ?> attributes, Mono<T> body) {
        return Mono.defer(() -> {
            FitaIntegration.OpenSpan span = FitaIntegration.span(name, attributes);
            if (span == null) return body;
            return Mono.from(within(span, body.doOnError(span::end).doOnSuccess(v -> span.end(null)).doOnCancel(() -> span.end(null))));
        });
    }

    /** The {@code Flux} inside a span, from the subscription to its end. */
    public static <T> Flux<T> span(String name, Map<String, ?> attributes, Flux<T> body) {
        return Flux.defer(() -> {
            FitaIntegration.OpenSpan span = FitaIntegration.span(name, attributes);
            if (span == null) return body;
            return Flux.from(within(span, body.doOnError(span::end).doOnComplete(() -> span.end(null)).doOnCancel(() -> span.end(null))));
        });
    }

    private static <T> Publisher<T> within(FitaIntegration.OpenSpan span, Publisher<T> body) {
        return subscriber -> {
            Object unused = span.within(() -> {
                body.subscribe(subscriber);
                return null;
            });
        };
    }

    /** The {@code Mono} as a job: it says the job ran when it ends, or that it failed ({@link Fita#withHeartbeat}). */
    public static <T> Mono<T> withHeartbeat(String slug, Mono<T> job) {
        return Mono.defer(() -> {
            long started = System.nanoTime();
            return job.doOnError(e -> ended(slug, HeartbeatStatus.ERROR, started)).doOnSuccess(v -> ended(slug, HeartbeatStatus.OK, started));
        });
    }

    /** The {@code Flux} as a job. */
    public static <T> Flux<T> withHeartbeat(String slug, Flux<T> job) {
        return Flux.defer(() -> {
            long started = System.nanoTime();
            return job.doOnError(e -> ended(slug, HeartbeatStatus.ERROR, started)).doOnComplete(() -> ended(slug, HeartbeatStatus.OK, started));
        });
    }

    private static void ended(String slug, HeartbeatStatus status, long started) {
        Fita.heartbeat(slug, status, Duration.ofNanos(System.nanoTime() - started));
    }
}
