package sh.fita;

import static org.junit.jupiter.api.Assertions.assertArrayEquals;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.TreeMap;
import org.junit.jupiter.api.Test;

/** The metrics contract ({@code contract/metrics.json}), case by case, read from the file. */
@SuppressWarnings("unchecked")
class MetricsContractTest {
    static double[] bounds(Map<String, Object> contract, String unit) {
        Map<String, Object> all = (Map<String, Object>) contract.get("bounds");
        List<Object> list = (List<Object>) all.getOrDefault(unit, all.get("default"));
        return list.stream().mapToDouble(n -> ((Number) n).doubleValue()).toArray();
    }

    static int limit(Map<String, Object> limits, String name, int fallback) {
        return limits != null && limits.get(name) != null ? ((Number) limits.get(name)).intValue() : fallback;
    }

    @Test
    void theIntervalTheLimitsAndTheBoundsAreTheOnesOfTheContract() throws Exception {
        Map<String, Object> c = ContractTest.load("metrics.json");
        assertEquals(((Number) c.get("interval_seconds")).longValue() * 1000, Metrics.INTERVAL_MS);
        Map<String, Object> limits = (Map<String, Object>) c.get("limits");
        Metrics.Limits l = Metrics.Limits.DEFAULT;
        assertEquals(limit(limits, "names", -1), l.names);
        assertEquals(limit(limits, "series_per_metric", -1), l.seriesPerMetric);
        assertEquals(limit(limits, "series", -1), l.series);
        assertEquals(limit(limits, "forget_hours", -1) * 3_600_000L, Metrics.FORGET_MS);
        assertEquals(limit(limits, "labels", -1), Metrics.MAX_LABELS);
        assertEquals(limit(limits, "name_length", -1), Metrics.MAX_NAME);
        assertEquals(limit(limits, "label_name_length", -1), Metrics.MAX_LABEL_NAME);
        assertEquals(limit(limits, "label_value_length", -1), Metrics.MAX_LABEL_VALUE);
        assertEquals(3, ((Map<String, Object>) c.get("bounds")).size());
        for (String unit : new String[] {"s", "By", "ms"}) assertArrayEquals(bounds(c, unit), Metrics.bounds(unit));
    }

    @Test
    void whatTurnsThemOn() throws Exception {
        List<Map<String, Object>> cases = ContractTest.list(ContractTest.load("metrics.json"), "mode");
        assertTrue(cases.size() >= 13);
        for (Map<String, Object> k : cases) {
            Metrics.Mode got = Metrics.mode(k.get("option"), (String) k.get("env"), Boolean.TRUE.equals(k.get("public_key")), m -> {});
            assertEquals(k.get("expected"), got.name().toLowerCase(Locale.ROOT), k.toString());
        }
    }

    static MetricType type(Object name) {
        for (MetricType t : MetricType.values()) if (t.name().toLowerCase(Locale.ROOT).equals(name)) return t;
        return null;
    }

    /** The points in the contract's format, without the empty buckets, and in a single order. */
    static Map<String, Object> shape(Map<String, Object> contract, List<Metrics.Point> points) {
        Map<String, Object> out = new TreeMap<>();
        for (Metrics.Point p : points) {
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("type", p.type.name().toLowerCase(Locale.ROOT));
            m.put("unit", p.unit);
            if (p.type == MetricType.HISTOGRAM) {
                assertArrayEquals(bounds(contract, p.unit), p.bounds);
                assertEquals(p.bounds.length + 1, p.counts.length);
                Map<String, Object> buckets = new TreeMap<>();
                for (int i = 0; i < p.counts.length; i++) if (p.counts[i] > 0) buckets.put(String.valueOf(i), p.counts[i]);
                m.put("buckets", buckets);
                m.put("count", p.count);
                m.put("sum", p.value);
            } else {
                m.put("value", p.value);
            }
            Object before = out.put(p.name + new TreeMap<>(p.labels), m);
            assertEquals(null, before, "one series, one point: " + p.name + p.labels);
        }
        return out;
    }

    static Map<String, Object> expected(List<Map<String, Object>> points) {
        Map<String, Object> out = new TreeMap<>();
        for (Map<String, Object> p : points) {
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("type", p.get("type"));
            m.put("unit", p.get("unit"));
            if ("histogram".equals(p.get("type"))) {
                m.put("buckets", new TreeMap<>((Map<String, Object>) p.get("buckets")));
                m.put("count", ((Number) p.get("count")).longValue());
                m.put("sum", ((Number) p.get("sum")).doubleValue());
            } else {
                m.put("value", ((Number) p.get("value")).doubleValue());
            }
            out.put(p.get("name") + "" + new TreeMap<>((Map<String, Object>) p.get("labels")), m);
        }
        return out;
    }

    @Test
    void eachListOfCalls() throws Exception {
        Map<String, Object> c = ContractTest.load("metrics.json");
        List<Map<String, Object>> cases = ContractTest.list(c, "aggregate");
        assertTrue(cases.size() >= 20);
        for (Map<String, Object> k : cases) {
            Map<String, Object> limits = (Map<String, Object>) k.get("limits");
            Metrics.Limits d = Metrics.Limits.DEFAULT;
            Metrics metrics = new Metrics(Redact.Policy.defaults(), (t, m) -> {}, new Metrics.Limits(
                    limit(limits, "names", d.names), limit(limits, "series_per_metric", d.seriesPerMetric), limit(limits, "series", d.series)),
                    System::currentTimeMillis);
            List<Object> sent = new ArrayList<>();
            for (Map<String, Object> call : ContractTest.list(k, "calls")) {
                if (Boolean.TRUE.equals(call.get("send"))) {
                    sent.add(shape(c, metrics.drain()));
                    continue;
                }
                Object value = call.get("value");
                metrics.record((String) call.get("name"), value instanceof Number ? (Number) value : null,
                        (Map<String, Object>) call.get("labels"), type(call.get("type")), (String) call.get("unit"));
            }
            List<Object> want = new ArrayList<>();
            for (Object points : (List<Object>) k.get("expected")) want.add(expected((List<Map<String, Object>>) points));
            if (sent.size() < want.size()) sent.add(shape(c, metrics.drain()));
            assertEquals(want, sent, (String) k.get("name"));
        }
    }

    @Test
    void theLabelsOfARequest() throws Exception {
        List<Map<String, Object>> cases = ContractTest.list(ContractTest.load("metrics.json"), "requests");
        assertTrue(cases.size() >= 5);
        for (Map<String, Object> k : cases) {
            Map<String, Object> r = (Map<String, Object>) k.get("request");
            Number status = (Number) r.get("status");
            assertEquals(k.get("expected"), Metrics.requestLabels((String) r.get("method"), (String) r.get("route"),
                    status == null ? null : status.intValue()), (String) k.get("name"));
        }
    }
}
