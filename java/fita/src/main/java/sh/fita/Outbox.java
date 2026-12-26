package sh.fita;

import java.time.Instant;
import java.time.ZoneOffset;
import java.time.format.DateTimeFormatter;
import java.util.LinkedHashMap;
import java.util.Locale;
import java.util.Map;
import java.util.function.Function;

/**
 * The path of an item to the queue, the same for all: the app's {@code beforeSend}, redaction
 * ({@link Redact}), always after it, and the JSON. In {@code development}, it stops at the console.
 */
final class Outbox {
    private static final DateTimeFormatter ISO =
            DateTimeFormatter.ofPattern("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.ROOT).withZone(ZoneOffset.UTC);

    private final Config config;
    private final Lanes lanes;
    private final Guard guard;

    Outbox(Config config, Lanes lanes, Guard guard) {
        this.config = config;
        this.lanes = lanes;
        this.guard = guard;
    }

    static String iso(long millis) {
        return ISO.format(Instant.ofEpochMilli(millis));
    }

    /** Puts {@code data} in the queue {@code lane}. {@code type} is what {@code beforeSend} sees. */
    @SuppressWarnings("unchecked")
    void send(String lane, String type, Map<String, Object> data, int priority, Function<Map<String, Object>, byte[]> toBytes) {
        Map<String, Object> item = new LinkedHashMap<>();
        item.put("type", type);
        item.put("data", data);
        Map<String, Object> seen = beforeSend(item);
        if (seen == null || !(seen.get("data") instanceof Map)) return;
        Object seenType = seen.get("type") != null ? seen.get("type") : type;
        Map<String, Object> clean = Redact.redactItem(seenType, (Map<String, ?>) seen.get("data"), config.policy);
        if (config.dryRun) {
            notSent(type + " " + Json.write(clean));
            return;
        }
        lanes.push(lane, toBytes.apply(clean), priority);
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

    /** An Analytics item ({@code identify}, {@code event} or {@code exposure}). */
    void event(Map<String, Object> data, int priority) {
        Map<String, Object> payload = new LinkedHashMap<>(data);
        payload.put("env", config.env);
        payload.put("dt", iso(System.currentTimeMillis()));
        send(Lanes.EVENTS, "event", payload, priority, Json::writeBytes);
    }

    /** A heartbeat's check-in, in the errors' queue: it has the app's slug and nothing to redact. */
    void checkIn(Map<String, Object> body) {
        if (config.dryRun) {
            notSent("check-in " + body.get("monitor_slug") + " " + body.get("status"));
            return;
        }
        Map<String, Object> item = new LinkedHashMap<>();
        item.put("type", "check_in");
        lanes.push(Lanes.ERRORS, Errors.envelope(new LinkedHashMap<>(), item, Json.writeBytes(body)), 3);
    }

    /** Writes to the console what would be sent, in {@code development}. */
    void notSent(String what) {
        guard.print("(development, not sent) " + what);
    }
}
