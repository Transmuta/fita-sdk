package sh.fita.tracing;

import io.opentelemetry.api.GlobalOpenTelemetry;
import io.opentelemetry.api.OpenTelemetry;
import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.SpanBuilder;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.Scope;
import java.lang.reflect.Field;
import java.util.Collection;
import java.util.List;
import java.util.Map;
import java.util.function.Consumer;
import java.util.function.Function;
import java.util.function.Supplier;
import java.util.stream.Collectors;

/** The spans of {@code Fita.span}, in the app's OpenTelemetry: the one given to {@link FitaTracing#use}, or the global one. */
final class AppSpans {
    private AppSpans() {}

    private static final String SCOPE = "sh.fita";
    static volatile OpenTelemetry used;

    /** Of a name and its attributes, what runs a body inside a new span and what ends it; {@code null} without tracing. */
    @SuppressWarnings("unchecked")
    static Object[] open(Object[] asked) {
        OpenTelemetry otel = used != null ? used : global();
        if (otel == null) return null;
        SpanBuilder builder = otel.getTracer(SCOPE).spanBuilder((String) asked[0]);
        for (Map.Entry<String, Object> e : ((Map<String, Object>) asked[1]).entrySet()) put(builder, e.getKey(), e.getValue());
        Span span = builder.startSpan();
        Context context = Context.current().with(span);
        Function<Supplier<Object>, Object> within = body -> {
            try (Scope s = context.makeCurrent()) {
                return body.get();
            }
        };
        Consumer<Throwable> end = error -> {
            try {
                if (error != null) TracingLink.fail(span, error);
            } finally {
                span.end();
            }
        };
        return new Object[] {within, end};
    }

    private static void put(SpanBuilder builder, String key, Object value) {
        try {
            if (value instanceof Boolean) {
                builder.setAttribute(key, (Boolean) value);
            } else if (value instanceof Double || value instanceof Float) {
                builder.setAttribute(key, ((Number) value).doubleValue());
            } else if (value instanceof Long || value instanceof Integer || value instanceof Short || value instanceof Byte) {
                builder.setAttribute(key, ((Number) value).longValue());
            } else if (value instanceof Collection) {
                List<String> texts = ((Collection<?>) value).stream().map(String::valueOf).collect(Collectors.toList());
                builder.setAttribute(AttributeKey.stringArrayKey(key), texts);
            } else if (value != null) {
                builder.setAttribute(key, value.toString());
            }
        } catch (RuntimeException e) {
            // an attribute that cannot be read is left out, and the span goes
        }
    }

    /**
     * The global OpenTelemetry, or {@code null} without one. It never calls {@code GlobalOpenTelemetry.get()} before
     * someone sets it: that would set an empty one, and the app's own registration would throw.
     */
    private static OpenTelemetry global() {
        try {
            return isSet() ? GlobalOpenTelemetry.get() : null;
        } catch (Throwable e) {
            return null;
        }
    }

    private static boolean isSet() throws ReflectiveOperationException {
        try {
            return (Boolean) GlobalOpenTelemetry.class.getMethod("isSet").invoke(null);
        } catch (NoSuchMethodException e) {
            // an OpenTelemetry from before isSet
            Field global = GlobalOpenTelemetry.class.getDeclaredField("globalOpenTelemetry");
            global.setAccessible(true);
            return global.get(null) != null;
        }
    }
}
