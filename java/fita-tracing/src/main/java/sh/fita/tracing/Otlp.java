package sh.fita.tracing;

import io.opentelemetry.api.common.AttributeKey;
import io.opentelemetry.api.common.Attributes;
import io.opentelemetry.api.trace.SpanKind;
import io.opentelemetry.api.trace.StatusCode;
import io.opentelemetry.sdk.common.InstrumentationScopeInfo;
import io.opentelemetry.sdk.trace.data.EventData;
import io.opentelemetry.sdk.trace.data.SpanData;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;
import java.util.function.Function;

/**
 * OTLP as JSON ({@code POST /v1/traces}): the ids in hexadecimal, the times in nanoseconds (text, because
 * they go past JSON's integer), the span kind in OTLP's numbering (which starts at 1), the status in OTLP's and
 * the attributes with the type of each value, already redacted by the main package. Before that, the values in a
 * database's query become {@code ?} ({@link QueryText}).
 *
 * <p>The result is made only of maps, lists, texts, numbers and booleans: the main package writes the JSON.
 */
final class Otlp {
    private Otlp() {}

    static Map<String, Object> value(Object v) {
        Map<String, Object> out = new LinkedHashMap<>();
        if (v instanceof String) {
            out.put("stringValue", v);
        } else if (v instanceof Boolean) {
            out.put("boolValue", v);
        } else if (v instanceof Long || v instanceof Integer || v instanceof Short || v instanceof Byte) {
            out.put("intValue", v.toString());
        } else if (v instanceof Double || v instanceof Float) {
            double d = ((Number) v).doubleValue();
            if (!Double.isFinite(d)) return null;
            out.put("doubleValue", d);
        } else if (v instanceof List) {
            List<Object> values = new ArrayList<>();
            for (Object item : (List<?>) v) {
                Map<String, Object> x = value(item);
                if (x != null) values.add(x);
            }
            Map<String, Object> array = new LinkedHashMap<>();
            array.put("values", values);
            out.put("arrayValue", array);
        } else {
            return null;
        }
        return out;
    }

    static Map<String, Object> raw(Attributes attributes) {
        Map<String, Object> out = new LinkedHashMap<>();
        if (attributes == null) return out;
        for (Map.Entry<AttributeKey<?>, Object> e : attributes.asMap().entrySet()) out.put(e.getKey().getKey(), e.getValue());
        return out;
    }

    // the address of an outgoing call without what can be a secret in its path (a webhook, a bot's token): the one the
    // app receives is its own, and stays. The query goes through the redaction by name
    private static void cleanAddress(Map<String, Object> attributes) {
        for (String name : new String[] {"url.full", "http.url"}) {
            Object url = attributes.get(name);
            if (url instanceof String) attributes.put(name, MainPackage.cleanUrl((String) url));
        }
        for (String name : new String[] {"url.path", "http.target"}) {
            if (!(attributes.get(name) instanceof String)) continue;
            String path = (String) attributes.get(name);
            int query = path.indexOf('?') < 0 ? path.length() : path.indexOf('?');
            attributes.put(name, MainPackage.cleanPath(HttpAttributes.host(attributes::get), path.substring(0, query)) + path.substring(query));
        }
    }

    // OpenTelemetry only reads the error of a recordException here, and its getMessage is app code: what cannot be
    // read goes without the attributes, and the span is sent
    private static Map<String, Object> eventAttributes(EventData e) {
        try {
            return raw(e.getAttributes());
        } catch (Throwable unreadable) {
            return new LinkedHashMap<>();
        }
    }

    /** Redacts and writes the attributes, in the order of the keys. */
    static List<Object> attributes(Map<String, Object> raw, Function<Map<String, Object>, Map<String, Object>> clean) {
        Map<String, Object> cleaned = new TreeMap<>(clean.apply(raw));
        List<Object> out = new ArrayList<>(cleaned.size());
        for (Map.Entry<String, Object> e : cleaned.entrySet()) {
            Map<String, Object> v = value(e.getValue());
            if (v == null) continue;
            Map<String, Object> kv = new LinkedHashMap<>();
            kv.put("key", e.getKey());
            kv.put("value", v);
            out.add(kv);
        }
        return out;
    }

    /** A loose text (the span name, which an instrumentation may build from the URL) with the same redaction. */
    static String text(String value, Function<Map<String, Object>, Map<String, Object>> clean) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("m", value);
        Object cleaned = clean.apply(m).get("m");
        return cleaned instanceof String ? (String) cleaned : "";
    }

    static int kind(SpanKind kind) {
        if (kind == null) return 0;
        switch (kind) {
            case INTERNAL:
                return 1;
            case SERVER:
                return 2;
            case CLIENT:
                return 3;
            case PRODUCER:
                return 4;
            case CONSUMER:
                return 5;
            default:
                return 0;
        }
    }

    static int status(StatusCode code) {
        if (code == StatusCode.OK) return 1;
        if (code == StatusCode.ERROR) return 2;
        return 0;
    }

    static Map<String, Object> span(SpanData s, Function<Map<String, Object>, Map<String, Object>> clean) {
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("traceId", s.getTraceId());
        out.put("spanId", s.getSpanId());
        if (s.getParentSpanContext() != null && s.getParentSpanContext().isValid()) {
            out.put("parentSpanId", s.getParentSpanContext().getSpanId());
        }
        // before the redaction, which cuts a long text
        Map<String, Object> attributes = raw(s.getAttributes());
        out.put("name", text(QueryText.hideSpan(s.getName(), attributes), clean));
        out.put("kind", kind(s.getKind()));
        long start = s.getStartEpochNanos();
        long end = s.getEndEpochNanos() == 0 ? start : s.getEndEpochNanos();
        out.put("startTimeUnixNano", Long.toString(start));
        out.put("endTimeUnixNano", Long.toString(end));
        if (s.getKind() == SpanKind.CLIENT) cleanAddress(attributes);
        out.put("attributes", attributes(attributes, clean));
        List<Object> events = new ArrayList<>();
        for (EventData e : s.getEvents()) {
            Map<String, Object> ev = new LinkedHashMap<>();
            ev.put("timeUnixNano", Long.toString(e.getEpochNanos()));
            ev.put("name", text(e.getName(), clean));
            ev.put("attributes", attributes(eventAttributes(e), clean));
            events.add(ev);
        }
        out.put("events", events);
        Map<String, Object> status = new LinkedHashMap<>();
        status.put("code", status(s.getStatus().getStatusCode()));
        String description = s.getStatus().getDescription();
        if (description != null && !description.isEmpty()) {
            status.put("message", text(description, clean));
        }
        out.put("status", status);
        return out;
    }

    /** A resourceSpans with the spans, grouped by instrumentation scope. */
    static Map<String, Object> resourceSpans(List<SpanData> spans, Map<String, Object> resource,
            Function<Map<String, Object>, Map<String, Object>> clean) {
        Map<String, Map<String, Object>> scopes = new LinkedHashMap<>();
        for (SpanData s : spans) {
            InstrumentationScopeInfo info = s.getInstrumentationScopeInfo();
            String name = info == null ? "" : info.getName();
            String version = info == null ? null : info.getVersion();
            String key = name + "@" + (version == null ? "" : version);
            Map<String, Object> entry = scopes.get(key);
            if (entry == null) {
                Map<String, Object> scope = new LinkedHashMap<>();
                scope.put("name", name);
                if (version != null && !version.isEmpty()) scope.put("version", version);
                entry = new LinkedHashMap<>();
                entry.put("scope", scope);
                entry.put("spans", new ArrayList<Object>());
                scopes.put(key, entry);
            }
            @SuppressWarnings("unchecked")
            List<Object> list = (List<Object>) entry.get("spans");
            try {
                list.add(span(s, clean));
            } catch (RuntimeException e) {
                // a span that cannot be converted is left out, and the others are sent
            }
        }
        Map<String, Object> res = new LinkedHashMap<>();
        res.put("attributes", attributes(resource, clean));
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("resource", res);
        out.put("scopeSpans", new ArrayList<Object>(scopes.values()));
        return out;
    }
}
