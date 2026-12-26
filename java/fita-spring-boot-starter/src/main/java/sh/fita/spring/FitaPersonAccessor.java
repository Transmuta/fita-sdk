package sh.fita.spring;

import io.micrometer.context.ThreadLocalAccessor;
import sh.fita.FitaIntegration;

/**
 * The {@code withUser} user, with the request they are in, in Micrometer's {@code context-propagation}: Reactor (with
 * {@code Hooks.enableAutomaticContextPropagation()}, Spring Boot's
 * {@code spring.reactor.context-propagation=auto}) and {@code ContextSnapshot} carry the user from one thread
 * to another. Registered through the {@code ServiceLoader} of {@code ContextRegistry}.
 */
public final class FitaPersonAccessor implements ThreadLocalAccessor<Object> {
    /** The key in the Reactor context. */
    public static final String KEY = "sh.fita.person";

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
}
