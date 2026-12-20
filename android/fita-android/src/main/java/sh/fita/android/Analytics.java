package sh.fita.android;

import java.util.LinkedHashMap;
import java.util.Map;

/** The Analytics events, all with the device, the visit and the user. Without consent, none leaves. */
final class Analytics {
    private final Config config;
    private final Outbox outbox;
    private final Lane lane;
    private final Scope scope;
    private final Visit visit;
    private volatile String lastScreen;

    Analytics(Config config, Outbox outbox, Lane lane, Scope scope, Visit visit) {
        this.config = config;
        this.outbox = outbox;
        this.lane = lane;
        this.scope = scope;
        this.visit = visit;
    }

    /** {@code email} and {@code company} as the app passed them, or {@code null}. */
    void identify(Object email, Object company) {
        Map<String, Object> traits = new LinkedHashMap<>();
        if (email != null) traits.put("email", email);
        if (company != null) traits.put("company", company);
        Map<String, Object> e = item("identify");
        e.put("traits", traits);
        send(e, 2);
    }

    void track(String event, Map<String, ?> properties) {
        Map<String, Object> e = item("event");
        e.put("name", Text.cut(event, 200));
        e.put("properties", Text.fields(properties));
        send(e, 2);
    }

    /** The app launch: {@code startMs} is the start-up time, when known (negative otherwise). */
    void appOpen(boolean cold, long startMs) {
        Map<String, Object> properties = new LinkedHashMap<>();
        properties.put("cold", cold);
        if (startMs >= 0) properties.put("start_ms", startMs);
        Map<String, Object> e = item("event");
        e.put("name", "app.open");
        e.put("properties", properties);
        send(e, 2);
    }

    /** The screen that appeared. The same one again right after (rotating the device) does not count twice. */
    void screen(String path) {
        if (path.equals(lastScreen)) return;
        lastScreen = path;
        Map<String, Object> e = item("pageview");
        e.put("path", path);
        send(e, 2);
    }

    /**
     * The next screen counts, even if it is the same as before: another visit started, or consent was given
     * just now.
     */
    void forgetScreen() {
        lastScreen = null;
    }

    /** The user saw this flag's variant. */
    void exposure(String flag, String variant) {
        Map<String, Object> e = item("exposure");
        e.put("flag", flag);
        e.put("variant", variant);
        send(e, 1);
    }

    private static Map<String, Object> item(String type) {
        Map<String, Object> e = new LinkedHashMap<>();
        e.put("type", type);
        return e;
    }

    private void send(Map<String, Object> e, int priority) {
        if (!visit.consented()) return;
        visit.touch();
        Scope.Person person = scope.person();
        if (person != null) e.put("person_id", person.id);
        e.put("visitor_id", visit.visitorId());
        e.put("session_id", visit.sessionId());
        e.put("env", config.env);
        e.put("dt", Clock.iso(System.currentTimeMillis()));
        e.put("device", "app");
        String screen = scope.screen();
        if (screen != null && !e.containsKey("path")) e.put("path", screen);
        outbox.send(lane, "event", e, priority, Json::writeBytes);
    }
}
