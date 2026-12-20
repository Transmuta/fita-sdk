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

    Logs(Config config, Outbox outbox, People people) {
        this.config = config;
        this.outbox = outbox;
        this.people = people;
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
        Map<String, Object> own = Fields.copy(fields);
        Map<String, Object> data = new LinkedHashMap<>(own);
        // what belongs to the SDK wins over an app field with the same name
        putContext(data);
        data.put("dt", Outbox.iso(when));
        data.put("level", level);
        data.put("message", hideSecretValues(String.valueOf(message), own, config.policy));
        if (logger != null) data.put("logger", logger);
        outbox.send(Lanes.LOGS, "log", data, LEVELS.get(level), Json::writeBytes);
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
     * the SLF4J pairs), who wrote it, the time and the error, which becomes the {@code error} field.
     */
    void fromLibrary(String level, String message, Map<String, ?> fields, String logger, long when, Throwable thrown) {
        if (!enabled(level)) return;
        Map<String, Object> all = Fields.copy(fields);
        if (thrown != null) all.put("error", Errors.field(thrown));
        write(level, message, all, logger, when);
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
