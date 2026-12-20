package sh.fita.tracing;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertThrows;

import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.SpanKind;
import io.opentelemetry.api.trace.Tracer;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.Scope;
import io.opentelemetry.sdk.trace.SdkTracerProvider;
import io.opentelemetry.sdk.trace.samplers.SamplingDecision;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.function.Consumer;
import java.util.function.Function;
import java.util.function.Supplier;
import javax.management.Attribute;
import javax.management.AttributeList;
import javax.management.AttributeNotFoundException;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

/** What breaks in tracing stays in tracing: the app does not see it, and a bad span does not take the good ones along. */
@SuppressWarnings("unchecked")
class DefectsTest {
    final List<Map<String, Object>> sent = Collections.synchronizedList(new ArrayList<>());
    SdkTracerProvider provider;
    Tracer tracer;

    @BeforeEach
    void setUp() {
        Mailbox.tracing().set(null);
        Mailbox.sink().set(sink());
        provider = SdkTracerProvider.builder().addSpanProcessor(new FitaSpanProcessor()).build();
        tracer = provider.get("test");
    }

    @AfterEach
    void tearDown() {
        provider.shutdown();
        Mailbox.sink().set(null);
        Mailbox.tracing().set(null);
    }

    Map<String, Object> sink() {
        Map<String, Object> sink = new HashMap<>();
        sink.put("sendSpans", (Consumer<Map<String, Object>>) sent::add);
        sink.put("clean", (Function<Map<String, Object>, Map<String, Object>>) m -> {
            if ("bad".equals(m.get("m"))) throw new IllegalStateException("unreadable");
            return m;
        });
        sink.put("resource", (Supplier<Map<String, String>>) () -> Map.of("service", "shop", "env", "production", "version", "0.1.0"));
        sink.put("sampleRate", (Supplier<Double>) () -> 0.0);
        return sink;
    }

    <T> T link(String name) {
        return (T) ((Map<String, Object>) Mailbox.tracing().get()).get(name);
    }

    List<Map<String, Object>> spans() {
        List<Map<String, Object>> out = new ArrayList<>();
        synchronized (sent) {
            for (Map<String, Object> r : sent) out.addAll(TracingTest.spans(r));
        }
        return out;
    }

    static RuntimeException unreadable() {
        return new RuntimeException() {
            private static final long serialVersionUID = 1L;

            @Override
            public String getMessage() {
                throw new IllegalStateException("getMessage");
            }
        };
    }

    /** Any instrumentation stores the error, and OpenTelemetry only reads it when sending. */
    @Test
    void theSpanWithAnEventThatCannotBeReadGoesWithTheEventEmpty() {
        Span server = tracer.spanBuilder("GET /").setSpanKind(SpanKind.SERVER).startSpan();
        try {
            server.recordException(unreadable());
        } catch (IllegalStateException e) {
            // some versions of OpenTelemetry read it right away
        }
        server.setAttribute("error.type", "x");
        server.end();
        assertEquals(1, spans().size());
    }

    @Test
    void theErrorThatCannotBeReadStillMarksTheSpanAndTheTraceGoes() {
        RuntimeException unreadable = unreadable();
        Span server = tracer.spanBuilder("GET /").setSpanKind(SpanKind.SERVER).startSpan();
        try (Scope s = server.makeCurrent()) {
            this.<Consumer<Throwable>>link("onError").accept(unreadable);
        } finally {
            server.end();
        }
        assertEquals(1, spans().size(), "not sampled, sent because it had an error");
        assertEquals(Map.of("code", 2, "message", unreadable.getClass().getName()), spans().get(0).get("status"));
    }

    @Test
    void theSpanThatCannotBeConvertedDoesNotTakeTheOthersWithIt() {
        Mailbox.sink().set(null);
        for (String name : new String[] {"before", "bad", "after"}) tracer.spanBuilder(name).startSpan().end();
        Mailbox.sink().set(sink());
        this.<Runnable>link("flush").run();
        List<Object> names = new ArrayList<>();
        for (Map<String, Object> s : spans()) names.add(s.get("name"));
        assertEquals(List.of("before", "after"), names);
    }

    @Test
    void theSendThatFailsDoesNotLeaveTheThreadMarkedAsOfTheSdk() {
        Span server = tracer.spanBuilder("GET /").setSpanKind(SpanKind.SERVER).startSpan();
        IllegalStateException network = new IllegalStateException("network");
        Function<Supplier<Object>, Object> suppress = link("suppress");
        assertSame(network, assertThrows(IllegalStateException.class, () -> suppress.apply(() -> {
            throw network;
        })));
        server.setAttribute("error.type", "x");
        server.end();
        tracer.spanBuilder("after").setAttribute("error.type", "x").startSpan().end();
        assertEquals(2, spans().size(), "the app's spans on this thread are still sent");
    }

    @Test
    void afterTheShutdownNothingIsKeptNorSent() {
        tracer.spanBuilder("link").startSpan().end();
        FitaSpanProcessor off = new FitaSpanProcessor();
        SdkTracerProvider other = SdkTracerProvider.builder().addSpanProcessor(off).build();
        Span open = other.get("t").spanBuilder("open").startSpan();
        off.shutdown();
        sent.clear();
        open.setAttribute("error.type", "x");
        open.end();
        other.get("t").spanBuilder("new").setAttribute("error.type", "x").startSpan().end();
        assertEquals(List.of(), spans());
        other.shutdown();
    }

    @Test
    void theRateThatBreaksRecordsAndSendsEverything() {
        FitaSampler sampler = new FitaSampler(() -> {
            throw new IllegalStateException("defect");
        });
        assertEquals(SamplingDecision.RECORD_AND_SAMPLE, sampler.shouldSample(null, "4bf92f3577b34da6a3ce929d0e0e4736", "GET /",
                SpanKind.SERVER, Attributes.empty(), Collections.emptyList()).getDecision());
        assertEquals("FitaSampler", sampler.getDescription());
        Map<String, Object> broken = sink();
        broken.put("sampleRate", (Supplier<Double>) () -> {
            throw new IllegalStateException("defect");
        });
        Mailbox.sink().set(broken);
        assertEquals(1.0, Sampling.rate());
    }

    @Test
    void outsideASpanTheFlagAndTheErrorHaveWhereToGoNowhere() {
        tracer.spanBuilder("link").startSpan().end();
        this.<Consumer<String>>link("onUser").accept("u_1");
        this.<Consumer<Throwable>>link("onError").accept(new IllegalStateException("x"));
        assertNull(this.<Supplier<String[]>>link("current").get());
        assertSame(Context.root(), Context.current());
    }

    /** This package gets there before the main one in the javaagent: its box is the same as the one there. */
    @Test
    void theBoxIsReadOnlyAndListsNothing() throws Exception {
        Mailbox.Box box = new Mailbox.Box();
        assertSame(box.getAttribute("Sink"), box.getAttribute("Sink"));
        assertThrows(AttributeNotFoundException.class, () -> box.getAttribute("Other"));
        assertThrows(AttributeNotFoundException.class, () -> box.setAttribute(new Attribute("Sink", "x")));
        assertEquals(0, box.getAttributes(new String[] {"Sink"}).size());
        assertEquals(0, box.setAttributes(new AttributeList()).size());
        assertNull(box.invoke("x", null, null));
        assertEquals(0, box.getMBeanInfo().getAttributes().length);
    }
}
