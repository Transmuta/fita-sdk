package sh.fita.tracing;


import io.opentelemetry.sdk.trace.SdkTracerProvider;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.function.Consumer;
import java.util.function.Function;
import java.util.function.Supplier;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;

/** A provider with Fita's processor, against a fake {@code Sink} box, set up as the main package does. */
@SuppressWarnings("unchecked")
abstract class WithSink {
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
}
