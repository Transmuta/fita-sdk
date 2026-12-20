package sh.fita.tracing;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import io.opentelemetry.api.GlobalOpenTelemetry;
import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.SpanContext;
import io.opentelemetry.api.trace.SpanKind;
import io.opentelemetry.api.trace.StatusCode;
import io.opentelemetry.api.trace.TraceFlags;
import io.opentelemetry.api.trace.TraceState;
import io.opentelemetry.api.trace.Tracer;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.Scope;
import io.opentelemetry.sdk.trace.IdGenerator;
import io.opentelemetry.sdk.trace.SdkTracerProvider;
import io.opentelemetry.sdk.trace.samplers.SamplingDecision;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.function.Consumer;
import java.util.function.Function;
import java.util.function.Supplier;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

/**
 * The sampling and the wait of a trace with an error, by the rule that is the same in every language: the cut by
 * the {@code trace_id} of {@code contract/traces.json}, the outside mark that does not decide, what an error is
 * and the caps (lowered here).
 */
@SuppressWarnings("unchecked")
class SamplingTest {
    final List<Map<String, Object>> sent = Collections.synchronizedList(new ArrayList<>());
    final List<SdkTracerProvider> providers = new ArrayList<>();

    @BeforeEach
    void setUp() {
        Mailbox.tracing().set(null);
        sink(0.0);
    }

    @AfterEach
    void tearDown() {
        for (SdkTracerProvider p : providers) p.shutdown();
        Mailbox.sink().set(null);
        Mailbox.tracing().set(null);
    }

    void sink(double rate) {
        Map<String, Object> sink = new HashMap<>();
        sink.put("sendSpans", (Consumer<Map<String, Object>>) sent::add);
        sink.put("clean", (Function<Map<String, Object>, Map<String, Object>>) m -> m);
        sink.put("resource", (Supplier<Map<String, String>>) () -> Map.of("service", "shop", "env", "production", "version", "0.1.0"));
        sink.put("sampleRate", (Supplier<Double>) () -> rate);
        Mailbox.sink().set(sink);
    }

    Tracer tracer(FitaSpanProcessor processor) {
        SdkTracerProvider p = SdkTracerProvider.builder().addSpanProcessor(processor).build();
        providers.add(p);
        return p.get("test");
    }

    Tracer tracer() {
        return tracer(new FitaSpanProcessor());
    }

    List<String> names() {
        List<String> out = new ArrayList<>();
        synchronized (sent) {
            for (Map<String, Object> r : sent) for (Map<String, Object> s : TracingTest.spans(r)) out.add((String) s.get("name"));
        }
        return out;
    }

    // ----- the cut -----

    @Test
    void theDrawFollowsEveryCaseOfTheContract() throws Exception {
        Path file = Paths.get(System.getProperty("fita.contract", "../../contract")).resolve("traces.json");
        String json = new String(Files.readAllBytes(file), StandardCharsets.UTF_8);
        String cases = json.substring(json.indexOf("\"cases\""));
        Matcher block = Pattern.compile("\\{[^{}]*\\}").matcher(cases);
        int n = 0;
        while (block.find()) {
            String c = block.group();
            String traceId = field(c, "trace_id", "\"([0-9a-f]*)\"");
            double rate = Double.parseDouble(field(c, "rate", "(-?[0-9.eE+-]+)"));
            boolean expected = Boolean.parseBoolean(field(c, "expected", "(true|false)"));
            assertEquals(expected, Sampling.sampled(traceId, rate), traceId + " with the rate " + rate);
            n++;
        }
        int ids = json.split("\"trace_id\"", -1).length - 1;
        assertEquals(ids, n, "every case in the contract was checked");
        assertTrue(n >= 30, "the contract has the cases: " + n);
    }

    static String field(String block, String key, String value) {
        Matcher m = Pattern.compile("\"" + key + "\"\\s*:\\s*" + value).matcher(block);
        assertTrue(m.find(), key + " in " + block);
        return m.group(1);
    }

    // ----- the sampler -----

    static Context parent(boolean remote, boolean sampled) {
        TraceFlags flags = sampled ? TraceFlags.getSampled() : TraceFlags.getDefault();
        String trace = "4bf92f3577b34da6a3ce929d0e0e4736";
        String span = "00f067aa0ba902b7";
        SpanContext sc = remote
                ? SpanContext.createFromRemoteParent(trace, span, flags, TraceState.getDefault())
                : SpanContext.create(trace, span, flags, TraceState.getDefault());
        return Context.root().with(Span.wrap(sc));
    }

    static SamplingDecision decision(FitaSampler sampler, Context parent, String traceId) {
        return sampler.shouldSample(parent, traceId, "GET /", SpanKind.SERVER, Attributes.empty(), Collections.emptyList())
                .getDecision();
    }

    @Test
    void theSamplerRecordsEverySpanAndTheMarkFromOutsideDoesNotDecide() {
        FitaSampler none = new FitaSampler(() -> 0.0);
        FitaSampler all = new FitaSampler(() -> 1.0);
        String id = "4bf92f3577b34da6a3ce929d0e0e4736";
        assertEquals(SamplingDecision.RECORD_ONLY, decision(none, Context.root(), id), "without a parent, by trace_id");
        assertEquals(SamplingDecision.RECORD_ONLY, decision(none, parent(true, true), id),
                "a marked traceparent from outside does not decide: with the rate 0, it is not sampled");
        assertEquals(SamplingDecision.RECORD_AND_SAMPLE, decision(all, parent(true, false), id),
                "nor does an unmarked one: with the rate 1, it is sampled");
        assertEquals(SamplingDecision.RECORD_AND_SAMPLE, decision(none, parent(false, true), id),
                "the child of a span from this process follows the sampled parent");
        assertEquals(SamplingDecision.RECORD_ONLY, decision(all, parent(false, false), id),
                "and the unsampled parent");
        // the same cut as the contract
        String other = "0af7651916cd43dd8448eb211c80319c";
        assertEquals(SamplingDecision.RECORD_ONLY, decision(new FitaSampler(() -> 0.5), parent(true, true), other));
        assertEquals(SamplingDecision.RECORD_AND_SAMPLE, decision(new FitaSampler(() -> 0.6), parent(true, false), other));
    }

    @Test
    void startRecordsEverySpanAndMarksOnlyTheDrawnOne() {
        GlobalOpenTelemetry.resetForTest();
        FitaTracing t = FitaTracing.start(0.0);
        try {
            Mailbox.sink().set(null);
            Span span = GlobalOpenTelemetry.getTracer("global").spanBuilder("GET /").setParent(parent(true, true)).startSpan();
            assertTrue(span.isRecording(), "recorded, so that the error can arrive");
            assertFalse(span.getSpanContext().isSampled(), "and without the mark, even with the traceparent marked");
            span.end();
        } finally {
            t.shutdown();
            GlobalOpenTelemetry.resetForTest();
        }
    }

    @Test
    void theRequestFromOutsideWithTheMarkAndRateZeroDoesNotBecomeATrace() {
        Tracer tracer = tracer();
        Span server = tracer.spanBuilder("GET /").setParent(parent(true, true)).setSpanKind(SpanKind.SERVER).startSpan();
        try (Scope s = server.makeCurrent()) {
            tracer.spanBuilder("database").startSpan().end();
        } finally {
            server.end();
        }
        assertEquals(List.of(), names());
    }

    @Test
    void theDrawnSpanLeavesWhenItEnds() {
        sink(0.5);
        // the end of the trace_id at zero: sampled at any rate above 0
        SdkTracerProvider p = SdkTracerProvider.builder().setIdGenerator(new IdGenerator() {
            @Override
            public String generateSpanId() {
                return IdGenerator.random().generateSpanId();
            }

            @Override
            public String generateTraceId() {
                return "4bf92f3577b34da6a990000000000000";
            }
        }).addSpanProcessor(new FitaSpanProcessor()).build();
        providers.add(p);
        Tracer tracer = p.get("test");
        Span server = tracer.spanBuilder("GET /").setSpanKind(SpanKind.SERVER).startSpan();
        try (Scope s = server.makeCurrent()) {
            tracer.spanBuilder("database").startSpan().end();
            assertEquals(List.of("database"), names(), "a sampled one does not wait for the root span");
        } finally {
            server.end();
        }
        assertEquals(List.of("database", "GET /"), names());
    }

    @Test
    void theRateOfTheEnvironmentWinsAndTheWrongTextIsIgnored() {
        sink(0.5);
        assertEquals(0.25, Sampling.rate(" 0.25 "));
        assertEquals(1.0, Sampling.rate("7"));
        assertEquals(0.0, Sampling.rate("-1"));
        for (String wrong : new String[] {null, "", " ", "one tenth", "NaN", "Infinity"}) {
            assertEquals(0.5, Sampling.rate(wrong), "the one from init applies: " + wrong);
        }
        assertFalse(Sampling.sampled("curto", 0.5));
        assertFalse(Sampling.sampled("zzzzzzzzzzzzzzzzzzzz", 0.5), "what is not hexadecimal is not sampled");
        assertFalse(Sampling.sampled(null, 0.5));
    }

    // ----- what an error is -----

    /** A trace of a single span, with the rate 0: it arrives if the span had an error. */
    boolean arrives(SpanKind kind, Consumer<Span> mark) {
        sent.clear();
        Span span = tracer().spanBuilder("span").setSpanKind(kind).startSpan();
        mark.accept(span);
        span.end();
        return !names().isEmpty();
    }

    @Test
    void everyFormOfErrorCountsAndTheClient5xxDoesNot() {
        assertFalse(arrives(SpanKind.SERVER, s -> s.setAttribute("http.response.status_code", 200L)), "no error");
        assertTrue(arrives(SpanKind.INTERNAL, s -> s.setStatus(StatusCode.ERROR)), "the ERROR status");
        assertTrue(arrives(SpanKind.INTERNAL, s -> s.setAttribute("error.type", "timeout")), "the error.type attribute");
        assertTrue(arrives(SpanKind.INTERNAL, s -> s.addEvent("exception")), "the exception event");
        assertTrue(arrives(SpanKind.INTERNAL, s -> s.recordException(new IllegalStateException("x"))), "recordException");
        assertTrue(arrives(SpanKind.SERVER, s -> s.setAttribute("http.response.status_code", 500L)), "a server with a 500");
        assertTrue(arrives(SpanKind.SERVER, s -> s.setAttribute("http.status_code", 503L)), "the old attribute");
        assertTrue(arrives(SpanKind.SERVER, s -> s.setAttribute("http.response.status_code", "502")), "the status as text");
        assertFalse(arrives(SpanKind.SERVER, s -> s.setAttribute("http.response.status_code", 499L)), "a 4xx is not an error");
        assertFalse(arrives(SpanKind.CLIENT, s -> s.setAttribute("http.response.status_code", 503L)),
                "a client with a 5xx does not count by the attribute");
        assertTrue(arrives(SpanKind.CLIENT, s -> {
            s.setAttribute("http.response.status_code", 503L);
            s.setStatus(StatusCode.ERROR);
        }), "only with the ERROR status");
    }

    @Test
    void theFirstErrorSendsWhatWaitedAndWhatEndsAfter() {
        Tracer tracer = tracer();
        Span server = tracer.spanBuilder("GET /").setSpanKind(SpanKind.SERVER).startSpan();
        try (Scope s = server.makeCurrent()) {
            tracer.spanBuilder("database").startSpan().end();
            assertEquals(List.of(), names());
            tracer.spanBuilder("charge").setAttribute("error.type", "timeout").startSpan().end();
            assertEquals(List.of("database", "charge"), names(), "the error decides the trace right away");
            tracer.spanBuilder("avisa").startSpan().end();
        } finally {
            server.end();
        }
        assertEquals(List.of("database", "charge", "avisa", "GET /"), names());
    }

    // ----- the caps -----

    @Test
    void theLimitsAreTheSameInEveryLanguage() {
        assertEquals(1000, TailBuffer.MAX_SPANS_PER_TRACE);
        assertEquals(1000, TailBuffer.MAX_PENDING);
        assertEquals(50_000, TailBuffer.MAX_HELD);
        assertEquals(60, TailBuffer.MAX_WAIT_SECONDS);
        assertEquals(10_000, TailBuffer.MAX_DECIDED);
    }

    @Test
    void pastTheHeldSpansLimitTheOldestTracesAreLeftOut() {
        Tracer tracer = tracer(new FitaSpanProcessor(new TailBuffer(1000, 1000, 5, 60_000)));
        Span a = tracer.spanBuilder("A").setSpanKind(SpanKind.SERVER).startSpan();
        Span b = tracer.spanBuilder("B").setSpanKind(SpanKind.SERVER).startSpan();
        for (int i = 0; i < 3; i++) tracer.spanBuilder("A" + i).setParent(Context.root().with(a)).startSpan().end();
        for (int i = 0; i < 3; i++) tracer.spanBuilder("B" + i).setParent(Context.root().with(b)).startSpan().end();
        // 6 held, with a cap of 5: the oldest trace (A) is left out, and its later error does not bring it back;
        // B keeps waiting, and is sent whole with the error
        tracer.spanBuilder("A error").setParent(Context.root().with(a)).startSpan().setStatus(StatusCode.ERROR).end();
        tracer.spanBuilder("B error").setParent(Context.root().with(b)).startSpan().setStatus(StatusCode.ERROR).end();
        a.end();
        b.end();
        assertEquals(List.of("B0", "B1", "B2", "B error", "B"), names());
    }

    @Test
    void pastTheWaitingTracesLimitTheOldestIsLeftOutAndTheNewOneWaits() {
        Tracer tracer = tracer(new FitaSpanProcessor(new TailBuffer(1000, 2, 50_000, 60_000)));
        List<Span> roots = new ArrayList<>();
        for (String name : List.of("A", "B", "C")) {
            Span root = tracer.spanBuilder(name).setSpanKind(SpanKind.SERVER).startSpan();
            roots.add(root);
            tracer.spanBuilder(name + "0").setParent(Context.root().with(root)).startSpan().end();
        }
        Span c = roots.get(2);
        tracer.spanBuilder("C error").setParent(Context.root().with(c)).startSpan().setStatus(StatusCode.ERROR).end();
        for (Span root : roots) root.end();
        assertEquals(List.of("C0", "C error", "C"), names(), "a new trace with an error is sent whole");
    }

    @Test
    void pastALimitAfterAnErrorTheTraceStillGoes() {
        Tracer tracer = tracer(new FitaSpanProcessor(new TailBuffer(3, 1000, 50_000, 60_000)));
        Span server = tracer.spanBuilder("GET /").setSpanKind(SpanKind.SERVER).startSpan();
        try (Scope s = server.makeCurrent()) {
            tracer.spanBuilder("charge").startSpan().setStatus(StatusCode.ERROR).end();
            for (int i = 0; i < 5; i++) tracer.spanBuilder("after " + i).startSpan().end();
        } finally {
            server.end();
        }
        assertEquals(7, names().size(), "it went past the 3 spans, but already had an error: everything is sent");
        // and a trace without an error that goes past the cap is left out
        sent.clear();
        Span other = tracer.spanBuilder("GET /long").setSpanKind(SpanKind.SERVER).startSpan();
        try (Scope s = other.makeCurrent()) {
            for (int i = 0; i < 5; i++) tracer.spanBuilder("step " + i).startSpan().end();
        } finally {
            other.end();
        }
        assertEquals(List.of(), names());
    }

    @Test
    void pastTheWaitTheTraceWithoutErrorIsLeftOut() throws Exception {
        Tracer tracer = tracer(new FitaSpanProcessor(new TailBuffer(1000, 1000, 50_000, 1)));
        Span server = tracer.spanBuilder("GET /slow").setSpanKind(SpanKind.SERVER).startSpan();
        try (Scope s = server.makeCurrent()) {
            tracer.spanBuilder("passo").startSpan().end();
            Thread.sleep(20);
            // the next span of any trace sweeps what is past the deadline
            tracer.spanBuilder("other").setParent(Context.root()).startSpan().end();
            tracer.spanBuilder("late error").startSpan().setStatus(StatusCode.ERROR).end();
        } finally {
            server.end();
        }
        assertEquals(List.of(), names(), "decided by what it saw (no error): it is left out, and what ends later follows");
    }

    @Test
    void flushDoesNotSendTheTraceWithoutErrorThatStillWaits() {
        SdkTracerProvider p = SdkTracerProvider.builder().addSpanProcessor(new FitaSpanProcessor()).build();
        providers.add(p);
        Tracer tracer = p.get("test");
        Span server = tracer.spanBuilder("GET /").setSpanKind(SpanKind.SERVER).startSpan();
        try (Scope s = server.makeCurrent()) {
            tracer.spanBuilder("database").startSpan().end();
        }
        p.forceFlush().join(1, java.util.concurrent.TimeUnit.SECONDS);
        assertEquals(List.of(), names());
        p.shutdown().join(1, java.util.concurrent.TimeUnit.SECONDS);
        assertEquals(List.of(), names());
        server.end();
    }
}
