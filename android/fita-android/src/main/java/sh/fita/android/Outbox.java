package sh.fita.android;

import java.util.LinkedHashMap;
import java.util.Map;

/**
 * The path of an item to the queue, the same for all: the app's {@code beforeSend}, redaction ({@link Redact}),
 * always after it, and the JSON. In {@code development}, it stops at Logcat.
 */
final class Outbox {
    /** The redacted item becoming the bytes the queue keeps. */
    interface Encoder {
        byte[] encode(Map<String, Object> data);
    }

    private final Config config;
    private final Guard guard;
    private volatile boolean closed;

    Outbox(Config config, Guard guard) {
        this.config = config;
        this.guard = guard;
    }

    /**
     * Puts {@code data} in the queue. {@code type} is what {@code beforeSend} sees; the priority is that of
     * {@link Lane#push}.
     */
    @SuppressWarnings("unchecked")
    void send(Lane lane, String type, Map<String, Object> data, int priority, Encoder encoder) {
        if (closed) return;
        Map<String, Object> item = new LinkedHashMap<>();
        item.put("type", type);
        item.put("data", data);
        Map<String, Object> seen = beforeSend(item);
        if (seen == null || !(seen.get("data") instanceof Map)) return;
        Map<String, Object> clean = Redact.redactItem(item.get("type"), (Map<String, ?>) seen.get("data"), config.policy);
        if (config.dryRun) {
            guard.print(Guard.DEBUG, "(development, not sent) " + type + " " + Json.write(clean));
            return;
        }
        lane.push(encoder.encode(clean), priority);
    }

    private Map<String, Object> beforeSend(Map<String, Object> item) {
        if (config.beforeSend == null) return item;
        try {
            return config.beforeSend.apply(item);
        } catch (Throwable e) {
            guard.warn("before_send", "beforeSend threw an error, and the item was sent without it: " + Text.of(e));
            return item;
        }
    }

    /** A log or an event, in the size Fita takes ({@link Fit}). */
    byte[] fit(Map<String, Object> clean) {
        return Fit.encode(clean, guard);
    }

    /** Nothing else enters the queues, or Logcat. */
    void close() {
        closed = true;
    }
}
