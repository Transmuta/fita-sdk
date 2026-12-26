package sh.fita;

import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.function.Supplier;

/**
 * What goes with everything inside a request: the fields of the {@code withFields} around, the steps, the device it
 * came from and its route. It opens for each request an integration receives, and in a {@code withUser}, a
 * {@code withFields} or a function handler. It never changes, except for the steps, which the threads of the request
 * share: it goes from one to another as it is.
 */
final class RequestContext {
    final Map<String, Object> fields;
    final Trail trail;
    /** The device of the request ({@link Device}), for the flag rules by device; or {@code null}. */
    final String device;
    /** Is it routine (the health probe, a static file)? Then no span born in it goes to Fita. */
    final boolean routine;
    private final Supplier<String> route;

    private RequestContext(Map<String, Object> fields, Trail trail, String device, Supplier<String> route, boolean routine) {
        this.fields = fields;
        this.trail = trail;
        this.device = device;
        this.route = route;
        this.routine = routine;
    }

    /** {@code route}: gives the template, which the framework only knows after the request starts; or {@code null}. */
    static RequestContext open(String userAgent, Supplier<String> route, boolean routine) {
        return new RequestContext(Collections.emptyMap(), new Trail(), Device.of(userAgent), route, routine);
    }

    /** The same request, with more fields: the inner ones win, and the steps stay together. */
    RequestContext with(Map<?, ?> more) {
        Map<String, Object> all = new LinkedHashMap<>(fields);
        all.putAll(Fields.copy(more));
        return new RequestContext(Collections.unmodifiableMap(all), trail, device, route, routine);
    }

    /** The route's template ({@code /orders/{id}}), never the address; {@code null} without one. */
    String route() {
        try {
            String r = route == null ? null : route.get();
            return r == null || r.isEmpty() ? null : r;
        } catch (Throwable e) {
            return null; // the framework has already let go of the request
        }
    }
}
