package sh.fita;

import java.util.Collections;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.BiFunction;
import java.util.function.BiPredicate;
import java.util.function.BinaryOperator;
import java.util.function.Consumer;
import java.util.function.Function;
import java.util.function.Predicate;
import java.util.function.Supplier;
import java.util.function.UnaryOperator;

/**
 * The delivery point for traces, in the {@code Sink} box of {@link Bridge}: the tracing package converts the
 * spans and sends them through here, with the same key, the same redaction and the same queue. The names and
 * the types are the contract described there.
 */
final class TracingSink {
    private TracingSink() {}

    /** Puts the delivery point in the box, and returns how to take it out. */
    static Runnable install(Config c, Lanes lanes, Outbox outbox, People people, Guard guard) {
        Map<String, Object> sink = new HashMap<>();
        sink.put("sendSpans", (Consumer<Map<String, Object>>) resourceSpans -> guard.run("tracing", () -> {
            if (c.dryRun) outbox.notSent("trace");
            else lanes.push(Lanes.TRACES, Json.writeBytes(resourceSpans), 1);
        }));
        sink.put("clean", (Function<Map<String, Object>, Map<String, Object>>) attributes -> Redact.redactMap(attributes, c.policy));
        sink.put("aroundSecrets", (BiFunction<String, UnaryOperator<String>, String>) (query, read) -> Secrets.around(query, c.policy, "?", read));
        sink.put("resource", (Supplier<Map<String, String>>) () -> {
            Map<String, String> r = new HashMap<>();
            r.put("service", c.service);
            r.put("env", c.env);
            if (c.release != null) r.put("release", c.release);
            r.put("version", Version.VALUE);
            return r;
        });
        sink.put("sampleRate", (Supplier<Double>) () -> c.sampleRate);
        sink.put("isRoutine", (BiPredicate<String, String>) c.routine::covers);
        sink.put("inRoutine", (Supplier<Boolean>) () -> people.request() != null && people.request().routine);
        sink.put("isTarget", (Predicate<String>) url -> Address.isTarget(url, c.targets));
        sink.put("cleanUrl", (UnaryOperator<String>) url -> Address.cleanKeepingQuery(url, c.fullPaths));
        sink.put("cleanPath", (BinaryOperator<String>) (host, path) -> c.fullPaths ? path : Address.cleanPath(host, path));
        sink.put("step", (Supplier<Consumer<Object[]>>) () -> Steps.begin(c, people));
        Map<String, Object> mine = Collections.unmodifiableMap(sink);
        AtomicReference<Object> box = Bridge.sinkBox();
        box.set(mine);
        return () -> box.compareAndSet(mine, null);
    }
}
