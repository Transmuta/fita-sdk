package sh.fita.tracing;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertTrue;

import io.opentelemetry.api.GlobalOpenTelemetry;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.SpanContext;
import io.opentelemetry.api.trace.SpanKind;
import io.opentelemetry.api.trace.TraceFlags;
import io.opentelemetry.api.trace.TraceState;
import io.opentelemetry.api.trace.Tracer;
import io.opentelemetry.api.trace.propagation.W3CTraceContextPropagator;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.Scope;
import io.opentelemetry.context.propagation.TextMapPropagator;
import io.opentelemetry.sdk.OpenTelemetrySdk;
import io.opentelemetry.sdk.autoconfigure.AutoConfiguredOpenTelemetrySdk;
import java.net.URI;
import java.net.http.HttpRequest;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.function.BiPredicate;
import java.util.function.BinaryOperator;
import java.util.function.Consumer;
import java.util.function.Function;
import java.util.function.Predicate;
import java.util.function.Supplier;
import java.util.function.UnaryOperator;
import org.junit.jupiter.api.Test;

/** The routine that stays out, where the {@code traceparent} goes, the address of a call and the spans of the app. */
@SuppressWarnings("unchecked")
class OutgoingAndRoutineTest extends WithSink {
    final List<Object> steps = new ArrayList<>();
    boolean inRoutine;

    @Override
    Map<String, Object> fakeSink() {
        Map<String, Object> sink = super.fakeSink();
        sink.put("isRoutine", (BiPredicate<String, String>) (method, path) -> path.startsWith("/health"));
        sink.put("inRoutine", (Supplier<Boolean>) () -> inRoutine);
        sink.put("isTarget", (Predicate<String>) url -> url.startsWith("https://ours.example"));
        sink.put("cleanUrl", (UnaryOperator<String>) url -> url.replace("secret", "[redacted]"));
        sink.put("cleanPath", (BinaryOperator<String>) (host, path) -> "/" + host + path.replace("secret", "[redacted]"));
        sink.put("step", (Supplier<Consumer<Object[]>>) () -> call -> steps.add(Arrays.asList(call)));
        return sink;
    }

    List<Object> names() {
        List<Object> out = new ArrayList<>();
        for (Map<String, Object> s : allSpans()) out.add(s.get("name"));
        return out;
    }

    @Test
    void theProbeAndWhatIsBornInItStayOutAndTheRestOfTheTraceGoes() {
        Tracer tracer = provider.get("test");
        // the trace came from another service, with another request in it
        Context caller = Context.root().with(Span.wrap(SpanContext.createFromRemoteParent("0af7651916cd43dd8448eb211c80319c",
                "b7ad6b7169203331", TraceFlags.getSampled(), TraceState.getDefault())));
        Span probe = tracer.spanBuilder("GET /health").setParent(caller).setSpanKind(SpanKind.SERVER).setAttribute("http.request.method", "GET")
                .setAttribute("url.path", "/health").startSpan();
        Span late;
        try (Scope s = probe.makeCurrent()) {
            tracer.spanBuilder("SELECT 1").startSpan().end();
            late = tracer.spanBuilder("late").startSpan();
        }
        probe.end();
        tracer.spanBuilder("after the end").setParent(Context.root().with(probe)).startSpan().end();
        late.end();
        tracer.spanBuilder("GET /orders").setParent(caller).setSpanKind(SpanKind.SERVER).setAttribute("http.method", "GET")
                .setAttribute("http.url", "http://shop/orders").startSpan().end();
        inRoutine = true;
        tracer.spanBuilder("in a thread of a probe").startSpan().end();
        inRoutine = false;
        Span micrometer = tracer.spanBuilder("http get /health").setSpanKind(SpanKind.SERVER).startSpan();
        micrometer.setAttribute("http.url", "http://shop/health?x=1");
        micrometer.end();
        assertEquals(List.of("GET /orders"), names());
    }

    @Test
    void aFloodOfProbesDoesNotForgetTheOneInCourse() {
        Tracer tracer = provider.get("test");
        Span slow = tracer.spanBuilder("GET /health").setSpanKind(SpanKind.SERVER).setAttribute("http.request.method", "GET")
                .setAttribute("url.path", "/health").startSpan();
        for (int i = 0; i < 6_000; i++) {
            tracer.spanBuilder("GET /health").setSpanKind(SpanKind.SERVER).setAttribute("http.request.method", "GET")
                    .setAttribute("url.path", "/health").startSpan().end();
        }
        tracer.spanBuilder("SELECT 1").setParent(Context.root().with(slow)).startSpan().end();
        slow.end();
        assertEquals(List.of(), names());
    }

    private static String injected(TextMapPropagator propagator, Span span, Object carrier) {
        Map<String, String> headers = new HashMap<>();
        propagator.inject(Context.root().with(span), carrier, (c, key, value) -> headers.put(key, value));
        return headers.get("traceparent");
    }

    @Test
    void theTraceparentGoesOnlyToTheTargetsAndAlwaysInAQueue() {
        TextMapPropagator propagator = FitaTracing.propagator(W3CTraceContextPropagator.getInstance());
        assertSame(propagator, FitaTracing.propagator(propagator));
        assertNull(FitaTracing.propagator(null));
        assertEquals(W3CTraceContextPropagator.getInstance().fields(), propagator.fields());
        Tracer tracer = provider.get("test");
        Span ours = tracer.spanBuilder("GET").setSpanKind(SpanKind.CLIENT).setAttribute("url.full", "https://ours.example/x").startSpan();
        Span theirs = tracer.spanBuilder("GET").setSpanKind(SpanKind.CLIENT).setAttribute("http.url", "https://theirs.example/x").startSpan();
        Span unknown = tracer.spanBuilder("GET").setSpanKind(SpanKind.CLIENT).setAttribute("http.request.method", "GET").startSpan();
        Span bare = tracer.spanBuilder("GET").setSpanKind(SpanKind.CLIENT).startSpan();
        Span queue = tracer.spanBuilder("orders publish").setSpanKind(SpanKind.PRODUCER).startSpan();
        assertTrue(injected(propagator, ours, null).contains(ours.getSpanContext().getTraceId()));
        assertNull(injected(propagator, theirs, null));
        assertNull(injected(propagator, unknown, null));
        assertTrue(injected(propagator, bare, new HashMap<>()) != null, "it is not an HTTP call");
        assertTrue(injected(propagator, queue, null) != null);
        // Micrometer writes the attributes at the end: the request has the address
        assertTrue(injected(propagator, bare, HttpRequest.newBuilder(URI.create("https://ours.example/a")).build()) != null);
        assertNull(injected(propagator, bare, HttpRequest.newBuilder(URI.create("https://theirs.example/a")).build()));
        assertNull(injected(propagator, bare, HttpRequest.newBuilder(URI.create("https://theirs.example/a"))));
        Mailbox.sink().set(null);
        assertNull(injected(propagator, ours, null), "before init, nowhere");
        for (Span s : List.of(ours, theirs, unknown, bare, queue)) s.end();
    }

    @Test
    void theOutgoingCallIsAStepAndItsAddressIsClean() {
        Tracer tracer = provider.get("test");
        Span call = tracer.spanBuilder("POST").setSpanKind(SpanKind.CLIENT).setAttribute("http.request.method", "POST")
                .setAttribute("url.full", "https://x.example/secret?token=abc").setAttribute("url.path", "/secret")
                .setAttribute("server.address", "x.example").startSpan();
        call.setAttribute("http.response.status_code", 201L);
        call.end();
        tracer.spanBuilder("SELECT").setSpanKind(SpanKind.CLIENT).setAttribute("db.system", "postgresql").startSpan().end();
        Span old = tracer.spanBuilder("GET").setSpanKind(SpanKind.CLIENT).setAttribute("http.target", "/secret?a=1").setAttribute("http.host", "h:8080").startSpan();
        old.end();
        Span server = tracer.spanBuilder("GET /secret").setSpanKind(SpanKind.SERVER).setAttribute("url.path", "/secret").startSpan();
        server.end();
        assertEquals(List.of(Arrays.asList("POST", "https://x.example/secret?token=abc", 201L)), steps);
        List<Map<String, Object>> spans = allSpans();
        assertEquals("https://x.example/[redacted]?token=[redacted]", attrs(spans.get(0)).get("url.full"));
        assertEquals("/x.example/[redacted]", attrs(spans.get(0)).get("url.path"));
        assertEquals("/h/[redacted]?a=1", attrs(spans.get(2)).get("http.target"));
        assertEquals("/secret", attrs(spans.get(3)).get("url.path"), "the app's own address stays");
    }

    @Test
    void theAppOpensItsOwnSpans() {
        Function<Object[], Object[]> span = (Function<Object[], Object[]>) link().get("span");
        assertNull(span.apply(new Object[] {"nowhere", Map.of()}), "without an OpenTelemetry, only the body runs");
        OpenTelemetrySdk otel = OpenTelemetrySdk.builder().setTracerProvider(provider).build();
        FitaTracing.use(otel);
        try {
            Object broken = new Object() {
                @Override
                public String toString() {
                    throw new IllegalStateException("broken");
                }
            };
            Map<String, Object> attributes = new HashMap<>(Map.of("n", 7, "d", 1.5, "b", true, "t", "x", "l", List.of("a", 2), "bad", broken));
            attributes.put("nothing", null);
            Object[] opened = span.apply(new Object[] {"charge", attributes});
            Object inside = ((Function<Supplier<Object>, Object>) opened[0]).apply(() -> Span.current().getSpanContext().getSpanId());
            ((Consumer<Throwable>) opened[1]).accept(new IllegalStateException("declined"));
            Map<String, Object> got = allSpans().get(0);
            assertEquals(inside, got.get("spanId"));
            assertEquals("7", attrs(got).get("n"));
            assertEquals(1.5, attrs(got).get("d"));
            assertTrue(!attrs(got).containsKey("bad"));
            assertEquals(Map.of("code", 2, "message", "declined"), got.get("status"));
        } finally {
            FitaTracing.use(null);
        }
        // looking for the global one does not set it: the app's own registration would throw
        GlobalOpenTelemetry.set(otel);
        try {
            assertTrue(span.apply(new Object[] {"global", Map.of()}) != null);
        } finally {
            GlobalOpenTelemetry.resetForTest();
        }
    }

    @Test
    void theAutoConfiguredPropagatorAsksToo() {
        OpenTelemetrySdk sdk = AutoConfiguredOpenTelemetrySdk.builder().addPropertiesSupplier(() -> Map.of("otel.traces.exporter", "none",
                "otel.metrics.exporter", "none", "otel.logs.exporter", "none")).build().getOpenTelemetrySdk();
        try {
            Span theirs = sdk.getTracer("x").spanBuilder("GET").setSpanKind(SpanKind.CLIENT).setAttribute("url.full", "https://theirs.example").startSpan();
            assertNull(injected(sdk.getPropagators().getTextMapPropagator(), theirs, null));
            theirs.end();
        } finally {
            sdk.close();
        }
    }
}
