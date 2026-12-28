package sh.fita;

import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * The last steps of a request before an error, which go along with it in Sentry's format
 * ({@code contract/breadcrumbs.json}). The trail belongs to the request, never to the process: one shared by
 * everything would put one user's steps on another user's error. The threads of a request share it.
 */
final class Trail {
    static final int MAX = 50;
    static final int MAX_MESSAGE = 300;

    private final ArrayDeque<Map<String, Object>> steps = new ArrayDeque<>(); // it is its own lock

    private void add(Map<String, Object> step) {
        step.put("timestamp", System.currentTimeMillis() / 1000.0);
        synchronized (steps) {
            if (steps.size() >= MAX) steps.poll();
            steps.add(step);
        }
    }

    /** A log the app wrote: its level, in Sentry's words, and its message, without the fields. */
    void log(String level, String message) {
        Map<String, Object> step = new LinkedHashMap<>();
        step.put("category", "log");
        step.put("level", level.equals("warn") ? "warning" : level);
        // before the cut, which could leave half a password, and with the lines, by which a driver's are known
        String start = Text.cut(message, MAX_MESSAGE * 4);
        step.put("message", shorten(DriverText.clean(start, start.length() < message.length())));
        add(step);
    }

    /** A call the app made; {@code url} already clean, and {@code status} null without a response. */
    void http(String method, String url, Integer status) {
        Map<String, Object> data = new LinkedHashMap<>();
        data.put("method", method);
        data.put("url", url);
        if (status != null) data.put("status_code", status);
        Map<String, Object> step = new LinkedHashMap<>();
        step.put("category", "http");
        step.put("type", "http");
        step.put("data", data);
        add(step);
    }

    /** The steps, from the oldest, in a copy. */
    List<Map<String, Object>> values() {
        synchronized (steps) {
            return new ArrayList<>(steps);
        }
    }

    /** The text without line breaks or extra spaces, up to the limit. */
    static String shorten(String text) {
        StringBuilder out = new StringBuilder();
        for (int i = 0; i < text.length() && out.length() <= MAX_MESSAGE; i++) {
            char c = text.charAt(i);
            if (!Character.isWhitespace(c)) out.append(c);
            else if (out.length() > 0 && out.charAt(out.length() - 1) != ' ') out.append(' ');
        }
        String clean = out.toString().trim();
        return clean.length() > MAX_MESSAGE ? Text.cut(clean, MAX_MESSAGE - 1) + "…" : clean;
    }
}
