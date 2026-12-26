package sh.fita.tracing;

import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.SpanKind;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.propagation.TextMapGetter;
import io.opentelemetry.context.propagation.TextMapPropagator;
import io.opentelemetry.context.propagation.TextMapSetter;
import io.opentelemetry.sdk.trace.ReadableSpan;
import java.lang.reflect.Method;
import java.lang.reflect.Modifier;
import java.util.Collection;

/**
 * The app's propagator, which writes the trace in an outgoing HTTP call only when its address is one of the
 * {@code tracePropagationTargets} ({@code contract/targets.json}): the id of the trace does not go to another company.
 * What is not an HTTP call (a message in the app's own queue) always carries it, and what comes in is always read.
 */
final class TargetsPropagator implements TextMapPropagator {
    private final TextMapPropagator inner;

    TargetsPropagator(TextMapPropagator inner) {
        this.inner = inner;
    }

    @Override
    public Collection<String> fields() {
        return inner.fields();
    }

    @Override
    public <C> void inject(Context context, C carrier, TextMapSetter<C> setter) {
        if (context == null || goes(context, carrier)) inner.inject(context, carrier, setter);
    }

    @Override
    public <C> Context extract(Context context, C carrier, TextMapGetter<C> getter) {
        return inner.extract(context, carrier, getter);
    }

    private static boolean goes(Context context, Object carrier) {
        try {
            Span span = Span.fromContext(context);
            ReadableSpan known = span instanceof ReadableSpan ? (ReadableSpan) span : null;
            if (known != null && known.getKind() != SpanKind.CLIENT) return true;
            String url = known == null ? null : HttpAttributes.url(known::getAttribute);
            // Micrometer wraps the span, and only writes the attributes at the end: the request itself is what is known now
            if (url == null) url = address(carrier);
            if (url != null) return MainPackage.isTarget(url);
            return known == null || !HttpAttributes.isHttp(known::getAttribute);
        } catch (Throwable e) {
            return false;
        }
    }

    // the address of an HTTP client's request, by what the clients call it, or of what builds one
    private static String address(Object carrier) throws ReflectiveOperationException {
        if (carrier == null) return null;
        Object url = first(carrier, "getURI", "uri", "url", "getUrl", "getURL");
        if (url == null) {
            Object built = first(carrier, "build");
            if (built != null) url = first(built, "uri", "url", "getURI", "getUrl");
        }
        String text = url == null ? null : url.toString();
        return text != null && text.regionMatches(true, 0, "http", 0, 4) ? text : null;
    }

    private static Object first(Object from, String... getters) throws ReflectiveOperationException {
        for (String getter : getters) {
            Method m = method(from.getClass(), getter);
            if (m != null) return m.invoke(from);
        }
        return null;
    }

    // the class of the request is usually private to the client; the method is of a public class or interface over it
    private static Method method(Class<?> type, String name) {
        for (Class<?> c = type; c != null; c = c.getSuperclass()) {
            Method m = open(c, name);
            if (m != null) return m;
            for (Class<?> i : c.getInterfaces()) {
                m = method(i, name);
                if (m != null) return m;
            }
        }
        return null;
    }

    private static Method open(Class<?> type, String name) {
        try {
            Method m = type.getMethod(name);
            return m.getReturnType() != void.class && Modifier.isPublic(m.getDeclaringClass().getModifiers()) ? m : null;
        } catch (NoSuchMethodException e) {
            return null;
        }
    }
}
