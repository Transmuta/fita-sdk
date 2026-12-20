package sh.fita.spring;

import io.micrometer.context.ThreadLocalAccessor;
import org.springframework.util.ClassUtils;
import reactor.core.publisher.Mono;
import sh.fita.FitaIntegration;

/**
 * The {@code withUser} user in Micrometer's {@code context-propagation}: Reactor (with
 * {@code Hooks.enableAutomaticContextPropagation()}, Spring Boot's
 * {@code spring.reactor.context-propagation=auto}) and {@code ContextSnapshot} carry the user from one thread
 * to another. Registered through the {@code ServiceLoader} of {@code ContextRegistry}.
 */
public final class FitaPersonAccessor implements ThreadLocalAccessor<Object> {
    /** The key in the Reactor context. */
    public static final String KEY = "sh.fita.person";

    static final boolean AVAILABLE = ClassUtils.isPresent("io.micrometer.context.ThreadLocalAccessor", FitaPersonAccessor.class.getClassLoader())
            && ClassUtils.isPresent("reactor.core.publisher.Mono", FitaPersonAccessor.class.getClassLoader());

    /** Called by {@code ServiceLoader}. */
    public FitaPersonAccessor() {}

    @Override
    public Object key() {
        return KEY;
    }

    @Override
    public Object getValue() {
        return FitaIntegration.person();
    }

    @Override
    public void setValue(Object value) {
        FitaIntegration.enter(value);
    }

    @Override
    public void setValue() {
        FitaIntegration.leave(null);
    }

    @Override
    public void restore(Object previousValue) {
        FitaIntegration.leave(previousValue);
    }

    static Mono<Void> withPerson(Mono<Void> body, String id) {
        Object person = FitaIntegration.personFor(id);
        if (person == null) return body;
        return body.contextWrite(ctx -> ctx.put(KEY, person));
    }
}
