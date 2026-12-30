package sh.fita.android;

import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.regex.Pattern;

/**
 * Errors: the Java ones, with the chain of causes, and the native code crash from last time, both in Sentry's
 * format ({@link Errors}).
 */
final class Capture {
    private static final Pattern UUID =
            Pattern.compile("[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}");

    private final Config config;
    private final Outbox outbox;
    private final Lane lane;
    private final Scope scope;
    private final Device device;
    private final IdentityMemory<String> sent = new IdentityMemory<>();
    private volatile Failed failed = event -> {};
    private volatile String symbolsId; // null before the first read; empty when the app has none

    Capture(Config config, Outbox outbox, Lane lane, Scope scope, Device device) {
        this.config = config;
        this.outbox = outbox;
        this.lane = lane;
        this.scope = scope;
        this.device = device;
    }

    /** Who wants to know of an error that is on its way, already without what never leaves the app. */
    interface Failed {
        void event(Map<String, Object> clean);
    }

    void onFailed(Failed next) {
        failed = next;
    }

    /**
     * Sends the error and returns the event id. {@code mechanism} says what caught it, and {@code handled},
     * whether the app handled it. One that was already sent is not sent again: the id is the earlier one. When nobody
     * handled it, one whose cause was already sent is not either (the app reported it, and threw it again inside
     * another). One the app chose to ignore gives {@code null}.
     */
    String send(Throwable error, Map<String, ?> fields, boolean handled, String mechanism) {
        String before = error == null ? null : handled ? sent.get(error) : sent.ofChain(error);
        if (before != null) return before;
        if (error != null && config.ignored.matches(error)) return null;
        String id = Errors.eventId();
        if (error != null) sent.put(error, id);
        List<Map<String, Object>> values = Errors.exceptionValues(error);
        Map<String, Object> how = new LinkedHashMap<>();
        how.put("type", mechanism);
        how.put("handled", handled);
        values.get(values.size() - 1).put("mechanism", how);

        Map<String, Object> event = new LinkedHashMap<>();
        event.put("event_id", id);
        event.put("timestamp", now());
        event.put("platform", "java");
        event.put("level", "error");
        event.put("environment", config.env);
        event.put("exception", exception(values));
        event.put("tags", scope.tags());
        event.put("extra", extra(error, fields));
        event.put("contexts", device.contexts());
        event.put("sdk", Errors.sdk());
        if (config.release != null) event.put("release", config.release);
        scope.putUser(event);
        enqueue(event, mapping(), failed);
        return id;
    }

    // the app's fields and, under them, what the error says besides its message
    private static Map<String, Object> extra(Throwable error, Map<String, ?> fields) {
        Map<String, Object> out = new LinkedHashMap<>();
        if (error != null) {
            for (Map.Entry<String, Object> e : ErrorDetails.of(error).entrySet()) out.put("error." + e.getKey(), e.getValue());
        }
        out.putAll(Text.fields(fields));
        return out;
    }

    /**
     * The crash from last time. The scope ({@code scopeJson}) is the one from when the app died, as
     * {@link Scope} passed it: the user and the version may be different now. Without it (a record cut in the
     * middle), the current environment, version and device apply, and the error goes without a user.
     */
    void sendNative(String id, Map<String, Object> exception, List<Map<String, Object>> images, double time,
            Map<String, Object> extra, String scopeJson) {
        Object parsed = Json.parseOrNull(scopeJson);
        Map<?, ?> then = parsed instanceof Map ? (Map<?, ?>) parsed : Collections.emptyMap();
        Map<String, Object> event = new LinkedHashMap<>();
        event.put("event_id", id);
        event.put("timestamp", time > 0 ? time : now());
        event.put("platform", "native");
        event.put("level", "fatal");
        event.put("environment", then.get("env") instanceof String ? then.get("env") : config.env);
        List<Map<String, Object>> values = new ArrayList<>();
        values.add(exception);
        event.put("exception", exception(values));
        event.put("tags", then.get("tags") instanceof Map ? then.get("tags") : new LinkedHashMap<String, Object>());
        event.put("extra", extra);
        event.put("contexts", then.get("contexts") instanceof Map ? then.get("contexts") : device.contexts());
        event.put("sdk", Errors.sdk());
        Object release = then.isEmpty() ? config.release : then.get("release");
        if (release != null) event.put("release", release);
        if (then.get("user") instanceof Map) event.put("user", then.get("user"));
        enqueue(event, images, clean -> {});
        // the caller deletes the record right after: the error must already be on the device
        lane.persistNow();
    }

    // the app's beforeSend may change anything in the event: nothing here is read-only
    private static Map<String, Object> exception(List<Map<String, Object>> values) {
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("values", values);
        return out;
    }

    private static double now() {
        return System.currentTimeMillis() / 1000.0;
    }

    /**
     * The error into the queue. The images (what links the stack to the build's symbols) come in after
     * {@code beforeSend} and redaction: an id with many digits would look like a card.
     */
    private void enqueue(Map<String, Object> event, List<Map<String, Object>> images, Failed next) {
        outbox.send(lane, "error", event, 3, clean -> {
            if (!images.isEmpty()) clean.put("debug_meta", Collections.singletonMap("images", images));
            next.event(clean);
            return Errors.envelope(clean);
        });
    }

    /** This build's {@code mapping.txt}, by the id the Gradle plugin put in the app. */
    private List<Map<String, Object>> mapping() {
        if (symbolsId == null) {
            device.onDisk(() -> {
                String id = device.symbolsId();
                symbolsId = id != null && UUID.matcher(id.trim()).matches() ? id.trim().toLowerCase(Locale.ROOT) : "";
            });
        }
        if (symbolsId.isEmpty()) return Collections.emptyList();
        Map<String, Object> image = new LinkedHashMap<>();
        image.put("type", "proguard");
        image.put("uuid", symbolsId);
        return Collections.singletonList(image);
    }
}
