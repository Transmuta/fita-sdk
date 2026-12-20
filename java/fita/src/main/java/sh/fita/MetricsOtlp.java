package sh.fita;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/** The {@link Metrics} points in OTLP as JSON, with the sum as a delta. */
final class MetricsOtlp {
    private MetricsOtlp() {}

    private static List<Object> attributes(Map<String, String> labels) {
        List<Object> out = new ArrayList<>(labels.size());
        for (Map.Entry<String, String> e : labels.entrySet()) {
            if (e.getValue() == null || e.getValue().isEmpty()) continue;
            out.add(attribute(e.getKey(), e.getValue()));
        }
        return out;
    }

    private static Map<String, Object> attribute(String key, String value) {
        Map<String, Object> a = new LinkedHashMap<>();
        a.put("key", key);
        a.put("value", Map.of("stringValue", value));
        return a;
    }

    /** An OTLP {@code resourceMetrics} as JSON, with the points grouped by name and the sum as a delta. */
    static Map<String, Object> resourceMetrics(List<Metrics.Point> points, Map<String, String> resource, long startMs, long endMs) {
        Map<String, List<Metrics.Point>> byName = new LinkedHashMap<>();
        for (Metrics.Point p : points) byName.computeIfAbsent(p.name, k -> new ArrayList<>()).add(p);
        List<Object> metrics = new ArrayList<>(byName.size());
        for (List<Metrics.Point> list : byName.values()) {
            Metrics.Point first = list.get(0);
            List<Object> dataPoints = new ArrayList<>(list.size());
            for (Metrics.Point p : list) dataPoints.add(dataPoint(p, startMs + "000000", endMs + "000000"));
            Map<String, Object> data = new LinkedHashMap<>();
            if (first.type != MetricType.GAUGE) data.put("aggregationTemporality", 1);
            if (first.type == MetricType.COUNTER) data.put("isMonotonic", true);
            data.put("dataPoints", dataPoints);
            Map<String, Object> metric = new LinkedHashMap<>();
            metric.put("name", first.name);
            if (!first.unit.isEmpty()) metric.put("unit", first.unit);
            metric.put(kind(first.type), data);
            metrics.add(metric);
        }
        Map<String, Object> scope = new LinkedHashMap<>();
        scope.put("scope", Version.sdk());
        scope.put("metrics", metrics);
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("resource", Map.of("attributes", attributes(resource)));
        out.put("scopeMetrics", List.of(scope));
        return out;
    }

    private static String kind(MetricType type) {
        if (type == MetricType.GAUGE) return "gauge";
        return type == MetricType.COUNTER ? "sum" : "histogram";
    }

    private static Map<String, Object> dataPoint(Metrics.Point p, String start, String end) {
        Map<String, Object> d = new LinkedHashMap<>();
        d.put("attributes", attributes(p.labels));
        if (p.type != MetricType.GAUGE) d.put("startTimeUnixNano", start);
        d.put("timeUnixNano", end);
        if (p.type == MetricType.HISTOGRAM) {
            d.put("count", p.count);
            d.put("sum", p.value);
            d.put("bucketCounts", p.counts);
            d.put("explicitBounds", p.bounds);
        } else {
            d.put("asDouble", p.value);
        }
        return d;
    }
}
