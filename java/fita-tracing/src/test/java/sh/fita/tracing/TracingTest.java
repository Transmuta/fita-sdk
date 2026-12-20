package sh.fita.tracing;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertTrue;

import io.opentelemetry.api.GlobalOpenTelemetry;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.SpanKind;
import io.opentelemetry.api.trace.Tracer;
import io.opentelemetry.context.Scope;
import io.opentelemetry.sdk.autoconfigure.AutoConfiguredOpenTelemetrySdk;
import io.opentelemetry.sdk.trace.SdkTracerProvider;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.function.BiConsumer;
import java.util.function.Consumer;
import java.util.function.Function;
import java.util.function.Supplier;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

/**
 * The processor against a fake {@code Sink} box, set up as the main package does: the contract between the two
 * packages is only the map of standard library functions.
 */
@SuppressWarnings("unchecked")
class TracingTest {
    final List<Map<String, Object>> sent = Collections.synchronizedList(new ArrayList<>());
    SdkTracerProvider provider;

    Map<String, Object> fakeSink() {
        Map<String, Object> sink = new HashMap<>();
        sink.put("sendSpans", (Consumer<Map<String, Object>>) sent::add);
        // the real redaction is the main package's; here, just enough to see that it runs
        sink.put("clean", (Function<Map<String, Object>, Map<String, Object>>) m -> {
            Map<String, Object> out = new LinkedHashMap<>();
            m.forEach((k, v) -> out.put(k, v instanceof String ? ((String) v).replaceAll("token=[^&]*", "token=[redacted]") : v));
            return out;
        });
        sink.put("resource", (Supplier<Map<String, String>>) () -> Map.of("service", "shop", "env", "production", "version", "0.1.0", "release", "r1"));
        return sink;
    }

    @BeforeEach
    void setUp() {
        Mailbox.sink().set(fakeSink());
        Mailbox.tracing().set(null);
        provider = SdkTracerProvider.builder().addSpanProcessor(FitaTracing.spanProcessor()).build();
    }

    @AfterEach
    void tearDown() {
        provider.shutdown();
        Mailbox.sink().set(null);
        Mailbox.tracing().set(null);
    }

    Map<String, Object> link() {
        return (Map<String, Object>) Mailbox.tracing().get();
    }

    static List<Map<String, Object>> spans(Map<String, Object> resourceSpans) {
        List<Map<String, Object>> out = new ArrayList<>();
        for (Object scope : (List<Object>) resourceSpans.get("scopeSpans")) {
            out.addAll((List<Map<String, Object>>) ((Map<String, Object>) scope).get("spans"));
        }
        return out;
    }

    List<Map<String, Object>> allSpans() {
        List<Map<String, Object>> out = new ArrayList<>();
        synchronized (sent) {
            for (Map<String, Object> r : sent) out.addAll(spans(r));
        }
        return out;
    }

    static Map<String, Object> attrs(Map<String, Object> span) {
        Map<String, Object> out = new LinkedHashMap<>();
        for (Object kv : (List<Object>) span.get("attributes")) {
            Map<String, Object> m = (Map<String, Object>) kv;
            out.put((String) m.get("key"), ((Map<String, Object>) m.get("value")).values().iterator().next());
        }
        return out;
    }

    @Test
    void theNamesOfASpanAndOfAnEventAreCleanedToo() {
        Span span = provider.get("test").spanBuilder("GET /cb?token=must-not-leak").startSpan();
        span.addEvent("rejected token=must-not-leak");
        span.end();
        Map<String, Object> got = allSpans().get(0);
        assertEquals("GET /cb?token=[redacted]", got.get("name"));
        assertEquals("rejected token=[redacted]", ((List<Map<String, Object>>) got.get("events")).get(0).get("name"));
    }

    @Test
    void theRequestBecomesOtlpWithThePersonTheFlagAndTheErrorOnTheRoot() {
        Tracer tracer = provider.get("test", "1.0");
        Span server = tracer.spanBuilder("GET /v1/checkout").setSpanKind(SpanKind.SERVER)
                .setAttribute("url.query", "token=must-not-leak&id=7").setAttribute("http.response.status_code", 502L).startSpan();
        String[] ids;
        try (Scope s = server.makeCurrent()) {
            Span child = tracer.spanBuilder("charge").startSpan();
            try (Scope c = child.makeCurrent()) {
                ids = ((Supplier<String[]>) link().get("current")).get();
                ((Consumer<String>) link().get("onUser")).accept("u_4932");
                ((BiConsumer<String, String>) link().get("onFlag")).accept("new-checkout", "on");
                ((Consumer<Throwable>) link().get("onError")).accept(new IllegalStateException("gateway down"));
            } finally {
                child.end();
            }
        } finally {
            server.end();
        }
        assertEquals(server.getSpanContext().getTraceId(), ids[0]);
        List<Map<String, Object>> spans = allSpans();
        assertEquals(2, spans.size());
        Map<String, Object> child = spans.get(0);
        Map<String, Object> root = spans.get(1);
        assertEquals(ids[1], child.get("spanId"));
        assertEquals(root.get("spanId"), child.get("parentSpanId"));
        assertNull(root.get("parentSpanId"));
        assertEquals(2, root.get("kind"));
        assertEquals(1, child.get("kind"));
        assertTrue(((String) root.get("startTimeUnixNano")).matches("\\d{19}"));
        Map<String, Object> r = attrs(root);
        assertEquals("u_4932", r.get("enduser.id"));
        assertEquals("on", r.get("flag.new-checkout"));
        assertEquals("token=[redacted]&id=7", r.get("url.query"));
        assertEquals("502", r.get("http.response.status_code"));
        Map<String, Object> c = attrs(child);
        assertEquals("u_4932", c.get("enduser.id"));
        assertEquals(Map.of("code", 2, "message", "gateway down"), child.get("status"));
        Map<String, Object> event = ((List<Map<String, Object>>) child.get("events")).get(0);
        assertEquals("exception", event.get("name"));
        assertEquals("java.lang.IllegalStateException", attrs(event).get("exception.type"));
        Map<String, Object> resource = attrs((Map<String, Object>) sent.get(0).get("resource"));
        assertEquals("shop", resource.get("service.name"));
        assertEquals("production", resource.get("deployment.environment.name"));
        assertEquals("r1", resource.get("service.version"));
        assertEquals("java", resource.get("telemetry.sdk.language"));
        Map<String, Object> scope = (Map<String, Object>) ((List<Map<String, Object>>) sent.get(0).get("scopeSpans")).get(0).get("scope");
        assertEquals(Map.of("name", "test", "version", "1.0"), scope);
    }

    @Test
    void spansBeforeInitWaitAndAreDeliveredWhenTheSinkArrives() {
        Mailbox.sink().set(null);
        Tracer tracer = provider.get("test");
        for (int i = 0; i < Delivery.MAX_WAITING + 10; i++) tracer.spanBuilder("early " + i).startSpan().end();
        assertTrue(sent.isEmpty());
        Mailbox.sink().set(fakeSink());
        ((Runnable) link().get("flush")).run();
        List<Map<String, Object>> spans = allSpans();
        assertEquals(Delivery.MAX_WAITING, spans.size());
        assertEquals("early 10", spans.get(0).get("name"));
        assertTrue(sent.size() >= Delivery.MAX_WAITING / 100);
    }

    @Test
    void theSdkSendRunsOutsideTracingAndItsSpanIsNotDelivered() {
        Tracer tracer = provider.get("test");
        Span request = tracer.spanBuilder("request").startSpan();
        Object[] inside = new Object[1];
        try (Scope s = request.makeCurrent()) {
            ((Supplier<String[]>) link().get("current")).get(); // links
            Object result = ((Function<Supplier<Object>, Object>) link().get("suppress")).apply(() -> {
                inside[0] = ((Supplier<String[]>) link().get("current")).get();
                // what the javaagent would do with the SDK's HttpClient
                tracer.spanBuilder("POST /v1/logs").setSpanKind(SpanKind.CLIENT).startSpan().end();
                return "sent";
            });
            assertEquals("sent", result);
        } finally {
            request.end();
        }
        assertNull(inside[0]);
        List<Map<String, Object>> spans = allSpans();
        assertEquals(1, spans.size());
        assertEquals("request", spans.get(0).get("name"));
    }

    @Test
    void aDefectOnTheOtherSideNeverReachesTheApp() {
        Map<String, Object> broken = new HashMap<>();
        broken.put("sendSpans", (Consumer<Map<String, Object>>) m -> {
            throw new IllegalStateException("defect");
        });
        broken.put("clean", "not a function");
        broken.put("resource", (Supplier<Map<String, String>>) () -> null);
        Mailbox.sink().set(broken);
        Tracer tracer = provider.get("test");
        Span s = tracer.spanBuilder("x").startSpan();
        s.end();
        assertTrue(provider.forceFlush().join(1, java.util.concurrent.TimeUnit.SECONDS).isSuccess());
    }

    @Test
    void shutdownGivesBackThePreviousLink() {
        Tracer tracer = provider.get("test");
        tracer.spanBuilder("link").startSpan().end();
        Object first = Mailbox.tracing().get();
        assertNotNull(first);
        SdkTracerProvider second = SdkTracerProvider.builder().addSpanProcessor(FitaTracing.spanProcessor()).build();
        second.get("t").spanBuilder("link").startSpan().end();
        assertFalse(first == Mailbox.tracing().get());
        second.shutdown();
        assertSame(first, Mailbox.tracing().get());
    }

    @Test
    void theAutoConfigurationFindsTheFitaProcessorByItself() {
        Map<String, String> props = Map.of("otel.traces.exporter", "none", "otel.metrics.exporter", "none",
                "otel.logs.exporter", "none", "otel.propagators", "tracecontext");
        AutoConfiguredOpenTelemetrySdk auto = AutoConfiguredOpenTelemetrySdk.builder().addPropertiesSupplier(() -> props).build();
        try {
            auto.getOpenTelemetrySdk().getTracer("auto").spanBuilder("through autoconfiguration").startSpan().end();
            List<Map<String, Object>> spans = allSpans();
            assertEquals(1, spans.size());
            assertEquals("through autoconfiguration", spans.get(0).get("name"));
        } finally {
            auto.getOpenTelemetrySdk().getSdkTracerProvider().shutdown();
        }
    }

    @Test
    void startRegistersTheGlobalOnceAndWarnsWhenTheAppAlreadyHasOne() {
        GlobalOpenTelemetry.resetForTest();
        try {
            FitaTracing t = FitaTracing.start(1.0);
            assertSame(t, FitaTracing.start());
            GlobalOpenTelemetry.getTracer("global").spanBuilder("through the global").startSpan().end();
            assertEquals("through the global", allSpans().get(0).get("name"));
            t.shutdown();
            // another start with the global already taken: it does not register a second one
            FitaTracing again = FitaTracing.start();
            again.shutdown();
        } finally {
            GlobalOpenTelemetry.resetForTest();
        }
    }

    @Test
    void theSampleRateOfTheStartStaysWithinZeroAndOneAndTheOneOfTheInitWins() {
        GlobalOpenTelemetry.resetForTest();
        try {
            assertEquals(1.0, Sampling.rate());
            double[][] askedAndUsed = {{0.25, 0.25}, {7, 1.0}, {-1, 0.0}, {Double.POSITIVE_INFINITY, 1.0}, {Double.NaN, 1.0}};
            for (double[] c : askedAndUsed) {
                FitaTracing t = FitaTracing.start(c[0]);
                assertEquals(c[1], Sampling.rate(), "the one asked for was " + c[0]);
                t.shutdown();
                assertEquals(1.0, Sampling.rate(), "after the shutdown, nobody asked");
                GlobalOpenTelemetry.resetForTest();
            }
            FitaTracing t = FitaTracing.start(0.25);
            Map<String, Object> sink = fakeSink();
            sink.put("sampleRate", (Supplier<Double>) () -> 0.5);
            Mailbox.sink().set(sink);
            assertEquals(0.5, Sampling.rate());
            t.shutdown();
        } finally {
            GlobalOpenTelemetry.resetForTest();
        }
    }

    void request(Tracer tracer, String name, boolean error) {
        Span server = tracer.spanBuilder(name).setSpanKind(SpanKind.SERVER).startSpan();
        try (Scope s = server.makeCurrent()) {
            Span db = tracer.spanBuilder(name + " database").startSpan();
            db.end();
            Span child = tracer.spanBuilder(name + " charge").startSpan();
            try (Scope c = child.makeCurrent()) {
                if (error) ((Consumer<Throwable>) link().get("onError")).accept(new IllegalStateException("gateway down"));
            } finally {
                child.end();
            }
            assertTrue(sent.isEmpty() || !name.equals("no error"), "nothing is sent before the root span ends");
        } finally {
            server.end();
        }
    }

    @Test
    void withSampleRateZeroTheRequestWithAnErrorArrivesWholeAndTheOtherDoesNot() {
        Map<String, Object> sink = fakeSink();
        sink.put("sampleRate", (Supplier<Double>) () -> 0.0);
        Mailbox.sink().set(sink);
        Tracer tracer = provider.get("test");
        request(tracer, "no error", false);
        assertTrue(sent.isEmpty(), "with no error and not sampled, the trace is not sent");
        request(tracer, "with error", true);
        List<String> names = new ArrayList<>();
        for (Map<String, Object> span : allSpans()) names.add((String) span.get("name"));
        assertEquals(List.of("with error database", "with error charge", "with error"), names, "the whole trace, and not only the span with the error");
        // a 5xx on the server span also counts as an error
        sent.clear();
        Span server = tracer.spanBuilder("GET 500").setSpanKind(SpanKind.SERVER).setAttribute("http.response.status_code", 503L).startSpan();
        server.end();
        assertEquals(1, allSpans().size());
    }

    @Test
    void withSampleRateOneNothingWaits() {
        Tracer tracer = provider.get("test");
        Span server = tracer.spanBuilder("GET /").setSpanKind(SpanKind.SERVER).startSpan();
        try (Scope s = server.makeCurrent()) {
            tracer.spanBuilder("child").startSpan().end();
            assertEquals(1, allSpans().size(), "with 1, the child is sent right away, without waiting for the root");
        } finally {
            server.end();
        }
    }

    @Test
    void theDrawIsByTheTraceIdAndTheErrorDecidesTheTraceAtOnce() {
        assertTrue(Sampling.sampled("0af7651916cd43dd8448eb211c80319c", 1.0));
        assertTrue(Sampling.sampled("0af7651916cd43dd0000000000000001", 0.01));
        assertFalse(Sampling.sampled("0af7651916cd43dd7fffffffffffffff", 0.5));
        assertFalse(Sampling.sampled("0af7651916cd43dd0000000000000001", 0.0));
        Map<String, Object> sink = fakeSink();
        sink.put("sampleRate", (Supplier<Double>) () -> 0.0);
        Mailbox.sink().set(sink);
        Tracer tracer = provider.get("test");
        Span server = tracer.spanBuilder("GET /long").setSpanKind(SpanKind.SERVER).startSpan();
        try (Scope s = server.makeCurrent()) {
            Span child = tracer.spanBuilder("error in the middle").startSpan();
            try (Scope c = child.makeCurrent()) {
                ((Consumer<Throwable>) link().get("onError")).accept(new IllegalStateException("x"));
            }
            child.end();
        }
        assertEquals(1, allSpans().size(), "the error decides the trace right away, without waiting for the root");
        server.end();
        assertEquals(2, allSpans().size(), "a root that ends later follows the decision");
    }

    @Test
    void theCaptureTakesTheContextToAnotherThread() throws Exception {
        Tracer tracer = provider.get("test");
        Span server = tracer.spanBuilder("GET /").setSpanKind(SpanKind.SERVER).startSpan();
        java.util.function.Function<Supplier<Object>, Object> run;
        try (Scope s = server.makeCurrent()) {
            run = ((Supplier<java.util.function.Function<Supplier<Object>, Object>>) link().get("capture")).get();
        }
        String[] seen = new String[1];
        Thread t = new Thread(() -> run.apply(() -> seen[0] = Span.current().getSpanContext().getSpanId()));
        t.start();
        t.join();
        server.end();
        assertEquals(server.getSpanContext().getSpanId(), seen[0]);
    }

    @Test
    void otlpValuesHaveTheirTypes() {
        assertEquals(Map.of("stringValue", "a"), Otlp.value("a"));
        assertEquals(Map.of("intValue", "7"), Otlp.value(7L));
        assertEquals(Map.of("doubleValue", 1.5), Otlp.value(1.5));
        assertEquals(Map.of("boolValue", true), Otlp.value(true));
        assertNull(Otlp.value(Double.NaN));
        assertEquals(Map.of("arrayValue", Map.of("values", List.of(Map.of("intValue", "1")))), Otlp.value(List.of(1L)));
    }
}
