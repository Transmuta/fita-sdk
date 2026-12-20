package sh.fita.android;

import java.util.Collections;
import java.util.HashMap;
import java.util.Map;

/** The app's logs, with who the user is, the variants and the screen. */
final class Logs {
    /** The levels, and the priority of each one in the queue. */
    static final Map<String, Integer> LEVELS = levels();

    private final Config config;
    private final Outbox outbox;
    private final Lane lane;
    private final Scope scope;

    Logs(Config config, Outbox outbox, Lane lane, Scope scope) {
        this.config = config;
        this.outbox = outbox;
        this.lane = lane;
        this.scope = scope;
    }

    private static Map<String, Integer> levels() {
        Map<String, Integer> out = new HashMap<>();
        out.put("debug", 0);
        out.put("info", 1);
        out.put("warn", 2);
        out.put("error", 3);
        return Collections.unmodifiableMap(out);
    }

    void write(String level, String message, Map<String, ?> fields) {
        Integer priority = LEVELS.get(level);
        if (priority == null || priority < config.minLevel) return;
        Map<String, Object> data = Text.fields(fields);
        // what is the SDK's wins over an app field with the same name
        data.put("service", config.service);
        data.put("env", config.env);
        if (config.release != null) data.put("release", config.release);
        String screen = scope.screen();
        if (screen != null) data.put("screen", screen);
        Scope.Person person = scope.person();
        if (person != null) data.put("user_id", person.id);
        scope.putFlags(data);
        data.put("dt", Clock.iso(System.currentTimeMillis()));
        data.put("level", level);
        data.put("message", String.valueOf(message));
        outbox.send(lane, "log", data, priority, Json::writeBytes);
    }
}
