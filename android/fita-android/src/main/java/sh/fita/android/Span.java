package sh.fita.android;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * One of the three things a device tells as a trace ({@code contract/device_spans.json}): the app's start, a screen until
 * its first drawing, and a request, also the one that never reached the server. Nothing in it is personal.
 */
final class Span {
    private static final int INTERNAL = 1;
    private static final int CLIENT = 3;

    final String name;
    private final int kind;
    private final long at; // ms since 1970
    private final long nanos;
    /** A failed request: it goes whatever the sampling says. */
    final boolean error;
    final Map<String, Object> attributes;

    private Span(String name, int kind, long at, long nanos, boolean error, Map<String, Object> attributes) {
        this.name = name;
        this.kind = kind;
        this.at = at;
        this.nanos = Math.max(0, nanos);
        this.error = error;
        this.attributes = attributes;
    }

    private static Map<String, Object> action(String action) {
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("fita.action", action);
        return out;
    }

    static Span start(boolean cold, long at, long nanos, String session) {
        String how = cold ? "cold" : "warm";
        Map<String, Object> a = action("app.start");
        a.put("fita.start", how);
        a.put("session.id", session);
        return new Span("app.start " + how, INTERNAL, at, nanos, false, a);
    }

    /** {@code null} without a name. */
    static Span screen(String name, long at, long nanos, String session) {
        String screen = SpanAddress.screen(name);
        if (screen.isEmpty()) return null;
        Map<String, Object> a = action("screen");
        a.put("fita.page", screen);
        a.put("session.id", session);
        return new Span("screen " + screen, INTERNAL, at, nanos, false, a);
    }

    /** {@code status} is 0 when there was no answer, and then {@code failure} says why. {@code null}: it is not HTTP. */
    static Span request(String method, String url, String screen, int status, String failure, long at, long nanos, String session) {
        SpanAddress address = SpanAddress.of(url);
        if (address == null) return null;
        String page = SpanAddress.screen(screen);
        Map<String, Object> a = action("request");
        if (!page.isEmpty()) a.put("fita.page", page);
        a.put("http.request.method", method);
        a.put("url.full", address.url);
        if (status > 0) a.put("http.response.status_code", status);
        else a.put("error.type", failure);
        a.put("session.id", session);
        boolean error = status > 0 ? status >= 500 : !Failure.ABORT.equals(failure);
        return new Span(method + " " + address.path, CLIENT, at, nanos, error, a);
    }

    /** What the app's {@code beforeSend} and the redaction see. */
    Map<String, Object> data() {
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("name", name);
        out.put("attributes", attributes);
        return out;
    }

    /** The span as OTLP writes it, with the texts {@code clean} has. The ids, the times and the error are the SDK's own. */
    byte[] otlp(Map<String, Object> clean, String traceId, String spanId) {
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("traceId", traceId);
        out.put("spanId", spanId);
        out.put("parentSpanId", "");
        out.put("name", Text.of(clean.get("name")));
        out.put("kind", kind);
        long start = at * 1_000_000;
        out.put("startTimeUnixNano", Long.toString(start));
        out.put("endTimeUnixNano", Long.toString(start + nanos));
        Object kept = clean.get("attributes");
        out.put("attributes", pairs(kept instanceof Map ? (Map<?, ?>) kept : new LinkedHashMap<>()));
        if (error) {
            Map<String, Object> status = new LinkedHashMap<>();
            status.put("code", 2);
            out.put("status", status);
        }
        return Json.writeBytes(out);
    }

    /** OTLP's list of attributes, where a whole number goes as text. What is empty is left out. */
    static List<Object> pairs(Map<?, ?> attributes) {
        List<Object> out = new ArrayList<>();
        for (Map.Entry<?, ?> e : attributes.entrySet()) {
            Object value = e.getValue();
            if (value == null || "".equals(value)) continue;
            boolean whole = value instanceof Integer || value instanceof Long;
            Map<String, Object> typed = new LinkedHashMap<>();
            typed.put(whole ? "intValue" : "stringValue", Text.of(value));
            Map<String, Object> pair = new LinkedHashMap<>();
            pair.put("key", Text.of(e.getKey()));
            pair.put("value", typed);
            out.add(pair);
        }
        return out;
    }
}
