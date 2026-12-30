package sh.fita;

import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/** Logs: those from {@code Fita.info} and those that come from the app's logging (JUL, Logback, Log4j2). */
final class Logs {
    /** The levels, and the priority of each one in the queue. */
    static final Map<String, Integer> LEVELS = levels();

    private final Config config;
    private final Outbox outbox;
    private final People people;
    private final Guard guard;
    private final Burst burst;

    Logs(Config config, Outbox outbox, People people, Guard guard) {
        this.config = config;
        this.outbox = outbox;
        this.people = people;
        this.guard = guard;
        this.burst = new Burst(config.burstMax, config.burstPeriodMs);
    }

    // and not a Map.of, which throws when asked for null
    private static Map<String, Integer> levels() {
        Map<String, Integer> out = new HashMap<>();
        out.put("debug", 0);
        out.put("info", 1);
        out.put("warn", 2);
        out.put("error", 3);
        return Collections.unmodifiableMap(out);
    }

    /** Does the level exist, and is it not below the minimum? */
    boolean enabled(String level) {
        Integer n = LEVELS.get(level);
        return n != null && n >= config.minLevel;
    }

    /** {@code logger}: who wrote it, or {@code null}; {@code when}: the time, in milliseconds. */
    void write(String level, String message, Map<String, ?> fields, String logger, long when) {
        if (!enabled(level)) return;
        String text = String.valueOf(message);
        RequestContext request = people.request();
        Map<String, Object> own = Fields.copy(fields);
        // before the cap: the step is the request's, and costs nothing to Fita
        if (config.breadcrumbs && request != null) request.trail.log(level, hideSecretValues(text, own, config.policy), logger, config.policy);
        Burst.Entry entry = burst.admit(System.currentTimeMillis(), LEVELS.get(level) >= LEVELS.get("warn"));
        if (entry.dropped > 0) sayDropped(entry.dropped);
        if (!entry.keep) return;
        // the closest to the log wins: its own fields over those of withFields, and the SDK's over the app's
        Map<String, Object> data = new LinkedHashMap<>();
        if (request != null) data.putAll(request.fields);
        data.putAll(own);
        putContext(data);
        data.put("dt", Outbox.iso(when));
        data.put("level", level);
        data.put("message", hideSecretValues(text, own, config.policy));
        if (logger != null) data.put("logger", logger);
        outbox.send(Lanes.LOGS, "log", data, LEVELS.get(level), Json::writeBytes);
    }

    /** The SDK's own log with what the burst cap dropped, which does not count against it. */
    private void sayDropped(int dropped) {
        guard.warn("burst", Burst.message(dropped) + " (the burst option). The ones over it do not reach Fita.");
        Map<String, Object> data = new LinkedHashMap<>();
        putContext(data);
        data.put("dt", Outbox.iso(System.currentTimeMillis()));
        data.put("level", "warn");
        data.put("message", Burst.message(dropped));
        data.put("fita.dropped", dropped);
        outbox.send(Lanes.LOGS, "log", data, LEVELS.get("warn"), Json::writeBytes);
    }

    /** Says what the burst cap dropped and was not said yet, at the flush. */
    void drainBurst() {
        int dropped = burst.drain();
        if (dropped > 0) sayDropped(dropped);
    }

    // the service, the user with their flags and the active span
    private void putContext(Map<String, Object> data) {
        data.put("service", config.service);
        data.put("env", config.env);
        if (config.release != null) data.put("release", config.release);
        Scope person = people.current();
        if (person != null) {
            data.put("user_id", person.id());
            person.putFlags(data);
        }
        Bridge.putSpan(data);
    }

    /**
     * A log that came from the app's logging: the level, the message already formatted, the fields (the MDC,
     * the SLF4J pairs), who wrote it, the time and the error, which becomes the {@code error} field. A message that is a
     * JSON object becomes the log it describes ({@link LogLine}); the fields that came apart win over its own.
     */
    void fromLibrary(String level, String message, Map<String, ?> fields, String logger, long when, Throwable thrown) {
        LogLine line = LogLine.read(message, level);
        String own = line == null ? level : line.level;
        if (!enabled(own)) return;
        Map<String, Object> all = line == null ? new LinkedHashMap<>() : line.fields;
        all.putAll(Fields.copy(fields));
        if (thrown != null) all.put("error", Errors.field(thrown));
        write(own, line == null ? message : line.message, all, logger, when);
    }

    /**
     * Was the log born in the SDK itself (on its threads, or in the {@code sh.fita} logger)? That one does not
     * go back to Fita: each request would become another.
     */
    static boolean ours(String logger) {
        return Threads.mine() || (logger != null && (logger.equals("sh.fita") || logger.startsWith("sh.fita.")));
    }

    /**
     * A message built from a template ({@code "login {}"} with the MDC, the SLF4J pairs, Log4j2's
     * {@code MapMessage}) carries the fields' values into the text. The value of a field with a secret name
     * (or a document's, if the app did not release it) leaves the text as {@code [redacted]}, as it leaves
     * the field; the longest first, so that one does not leave a piece of another.
     */
    static String hideSecretValues(String message, Map<String, ?> fields, Redact.Policy policy) {
        if (message.isEmpty()) return message;
        List<String> values = new ArrayList<>();
        for (Map.Entry<String, ?> e : fields.entrySet()) {
            Object v = e.getValue();
            if (v == null || v instanceof Map || v instanceof Iterable || !policy.isSecretName(e.getKey())) continue;
            String text = Text.of(v);
            if (!text.isEmpty() && !text.equals(Redact.REDACTED)) values.add(text);
        }
        values.sort((x, y) -> y.length() - x.length());
        String out = message;
        for (String v : values) out = out.replace(v, Redact.REDACTED);
        return out;
    }
}
