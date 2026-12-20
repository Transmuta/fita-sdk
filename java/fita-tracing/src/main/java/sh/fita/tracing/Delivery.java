package sh.fita.tracing;

import io.opentelemetry.sdk.trace.data.SpanData;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.function.Consumer;
import java.util.function.Function;
import java.util.function.Supplier;

/**
 * The delivery of spans to the main package (the {@code Sink} box of {@link Mailbox}), which sends them through
 * the same queue, key and redaction as logs. Before {@code Fita.init}, the spans wait here.
 */
final class Delivery {
    static final int MAX_WAITING = 2000;
    // one resourceSpans per send of up to 100: the main package's queue joins several in a single request
    private static final int SPANS_PER_ITEM = 100;

    private final List<SpanData> waiting = new ArrayList<>(); // it is its own lock

    @SuppressWarnings("unchecked")
    void deliver(List<SpanData> spans) {
        try {
            Object box = Mailbox.sink().get();
            List<SpanData> batch;
            synchronized (waiting) {
                waiting.addAll(spans);
                if (!(box instanceof Map)) {
                    int over = waiting.size() - MAX_WAITING;
                    if (over > 0) waiting.subList(0, over).clear();
                    return;
                }
                batch = new ArrayList<>(waiting);
                waiting.clear();
            }
            if (batch.isEmpty()) return;
            Map<String, Object> sink = (Map<String, Object>) box;
            Consumer<Map<String, Object>> send = (Consumer<Map<String, Object>>) sink.get("sendSpans");
            Function<Map<String, Object>, Map<String, Object>> clean =
                    (Function<Map<String, Object>, Map<String, Object>>) sink.get("clean");
            Map<String, Object> resource = resource(((Supplier<Map<String, String>>) sink.get("resource")).get());
            for (int start = 0; start < batch.size(); start += SPANS_PER_ITEM) {
                List<SpanData> part = batch.subList(start, Math.min(batch.size(), start + SPANS_PER_ITEM));
                send.accept(Otlp.resourceSpans(part, resource, clean));
            }
        } catch (Throwable e) {
            // tracing never takes the app down: what could not be delivered is left out
        }
    }

    // r: what the service is, as the main package says
    private static Map<String, Object> resource(Map<String, String> r) {
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("service.name", r.get("service"));
        out.put("deployment.environment.name", r.get("env"));
        out.put("telemetry.sdk.name", "fita-sh");
        out.put("telemetry.sdk.language", "java");
        out.put("telemetry.sdk.version", r.get("version"));
        if (r.get("release") != null) out.put("service.version", r.get("release"));
        return out;
    }

    /** Delivers what was waiting for {@code Fita.init}, if it has come. */
    void flush() {
        deliver(Collections.emptyList());
    }
}
