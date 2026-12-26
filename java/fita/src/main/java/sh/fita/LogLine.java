package sh.fita;

import java.nio.charset.StandardCharsets;
import java.util.Collections;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;

/**
 * A log line the app wrote as JSON ({@code contract/log-lines.json}, version 2): the object becomes a log with its own
 * level and fields. Without this the whole JSON was the message, no field could be filtered, and a
 * {@code "severity":"warning"} arrived as {@code info}. One that writes only an event and its data keeps the line as
 * the message.
 */
final class LogLine {
    /** Lines over this stay as text, unread: the reading is paid on the app's thread. */
    static final int MAX_BYTES = 65_536;
    private static final int MAX_DEPTH = 64;

    static final List<String> MESSAGE_NAMES = List.of("message", "msg", "@m", "short_message");
    static final List<String> LEVEL_NAMES = List.of("level", "severity", "lvl", "levelname", "loglevel", "@l", "log.level");
    static final List<String> TIME_NAMES = List.of("timestamp", "time", "ts", "@t", "@timestamp");
    static final Map<String, String> LEVELS = levels();

    final String message;
    final String level;
    final Map<String, Object> fields;

    private LogLine(String message, String level, Map<String, Object> fields) {
        this.message = message;
        this.level = level;
        this.fields = fields;
    }

    private static Map<String, String> levels() {
        Map<String, String> out = new HashMap<>();
        for (String n : "debug dbug trace verbose silly fine finer finest".split(" ", -1)) out.put(n, "debug");
        for (String n : "info information informational notice http log config".split(" ", -1)) out.put(n, "info");
        for (String n : "warn warning".split(" ", -1)) out.put(n, "warn");
        for (String n : "error eror err severe fatal panic dpanic crit critical alert emerg emergency".split(" ", -1)) out.put(n, "error");
        return Collections.unmodifiableMap(out);
    }

    /** The log in a JSON line, or {@code null} when the line is not one. {@code level}: the one it came with. */
    static LogLine read(String line, String level) {
        if (line.length() > MAX_BYTES) return null;
        String text = line.trim();
        if (!text.startsWith("{") || !text.endsWith("}")) return null;
        byte[] bytes = text.getBytes(StandardCharsets.UTF_8);
        if (bytes.length > MAX_BYTES) return null;
        Object parsed;
        try {
            parsed = Json.parse(bytes, MAX_BYTES, MAX_DEPTH);
        } catch (Json.ParseException e) {
            return null;
        }
        if (!(parsed instanceof Map)) return null;
        @SuppressWarnings("unchecked") // JSON only has text keys
        Map<String, Object> fields = new LinkedHashMap<>((Map<String, Object>) parsed);
        String message = null;
        for (String name : MESSAGE_NAMES) {
            Object v = fields.remove(name);
            if (message == null && v instanceof String && !((String) v).isEmpty()) message = (String) v;
        }
        String own = null;
        for (String name : LEVEL_NAMES) {
            Object v = fields.remove(name);
            if (own == null) own = level(v);
        }
        for (String name : TIME_NAMES) fields.remove(name);
        return new LogLine(message == null ? text : message, own == null ? level : own, fields);
    }

    // by name, or by pino's number; null when it is not a level
    private static String level(Object raw) {
        if (raw instanceof String) return LEVELS.get(((String) raw).toLowerCase(Locale.ROOT));
        if (!(raw instanceof Number)) return null;
        double n = ((Number) raw).doubleValue();
        return n >= 50 ? "error" : n >= 40 ? "warn" : n >= 30 ? "info" : "debug";
    }
}
