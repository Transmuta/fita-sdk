package sh.fita;

import java.util.LinkedHashMap;
import java.util.Map;

/**
 * "The job ran" (or failed), for the heartbeat with this slug in Monitors ({@code contract/heartbeats.json}). It goes as
 * the Sentry check-in, which Fita already reads with the project's secret key, in the errors' queue. Fita only marks a
 * heartbeat that accepts it (an option in it, off by default): a leaked key alone cannot silence the alert of a backup.
 */
final class Heartbeats {
    static final int MAX_SLUG = 128;

    private final Config config;
    private final Outbox outbox;
    private final Guard guard;

    Heartbeats(Config config, Outbox outbox, Guard guard) {
        this.config = config;
        this.outbox = outbox;
        this.guard = guard;
    }

    /** {@code millis}: how long the job took, or null. A slug that will not do sends nothing, with a warning. */
    void send(String slug, HeartbeatStatus status, Double millis) {
        Map<String, Object> body = body(slug, status, millis);
        if (body == null) {
            guard.warn("heartbeat", "heartbeat needs the heartbeat's slug, of up to " + MAX_SLUG + " characters: nothing was sent.");
            return;
        }
        outbox.checkIn(body);
    }

    /** The check-in, or {@code null} without a slug that will do. */
    Map<String, Object> body(String slug, HeartbeatStatus status, Double millis) {
        String name = slug == null ? "" : slug.trim();
        if (name.isEmpty() || name.length() > MAX_SLUG) return null;
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("check_in_id", Errors.eventId());
        out.put("monitor_slug", name);
        out.put("status", status == HeartbeatStatus.ERROR ? "error" : "ok");
        out.put("environment", config.env);
        if (config.release != null) out.put("release", config.release);
        if (millis != null && Double.isFinite(millis) && millis >= 0) out.put("duration", Math.round(millis) / 1000.0);
        return out;
    }
}
