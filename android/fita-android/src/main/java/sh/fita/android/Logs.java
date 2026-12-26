package sh.fita.android;

import java.util.Collections;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.Map;

/** The app's logs, with who the user is, the variants and the screen. */
final class Logs {
    /** The levels, and the priority of each one in the queue. */
    static final Map<String, Integer> LEVELS = levels();

    private final Config config;
    private final Outbox outbox;
    private final Lane lane;
    private final Scope scope;
    private final Guard guard;
    private final Burst burst;

    Logs(Config config, Outbox outbox, Lane lane, Scope scope, Guard guard) {
        this.config = config;
        this.outbox = outbox;
        this.lane = lane;
        this.scope = scope;
        this.guard = guard;
        this.burst = new Burst(config.burstMax, config.burstPeriodMs);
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
        Burst.Entry entry = burst.admit(System.currentTimeMillis(), priority >= LEVELS.get("warn"));
        if (entry.dropped > 0) say(entry.dropped);
        if (entry.keep) send(level, String.valueOf(message), Text.fields(fields));
    }

    /** Says what the burst cap dropped and was not said yet: the queue is about to be sent. */
    void sayDropped() {
        int dropped = burst.drain();
        if (dropped > 0) say(dropped);
    }

    // the SDK's own log with what the cap dropped, which does not count against it
    private void say(int dropped) {
        guard.warn("burst", Burst.message(dropped) + " (the burst option). The ones over it do not reach Fita.");
        Map<String, Object> fields = new LinkedHashMap<>();
        fields.put("fita.dropped", dropped);
        send("warn", Burst.message(dropped), fields);
    }

    private void send(String level, String message, Map<String, Object> data) {
        // what is the SDK's wins over an app field with the same name
        data.put("service", config.service);
        data.put("env", config.env);
        if (config.release != null) data.put("release", config.release);
        String screen = scope.screen();
        if (screen != null) data.put("screen", screen);
        Person person = scope.person();
        if (person != null) data.put("user_id", person.id);
        scope.putFlags(data);
        data.put("dt", Clock.iso(System.currentTimeMillis()));
        data.put("level", level);
        data.put("message", message);
        outbox.send(lane, "log", data, LEVELS.get(level), outbox::fit);
    }
}
