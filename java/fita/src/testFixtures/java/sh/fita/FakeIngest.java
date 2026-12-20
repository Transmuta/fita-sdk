package sh.fita;

import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.Executors;
import java.util.zip.GZIPInputStream;

/**
 * A fake ingest, on the machine itself: it stores what arrives and answers like Fita. The tests of the
 * integration packages use it too (Gradle's test fixtures, which are not published).
 */
public final class FakeIngest implements AutoCloseable {
    /** A request that arrived. */
    public static final class Received {
        public final String method;
        public final String path;
        public final String query;
        public final Map<String, String> headers;
        public final String body;

        Received(String method, String path, String query, Map<String, String> headers, String body) {
            this.method = method;
            this.path = path;
            this.query = query;
            this.headers = headers;
            this.body = body;
        }

        public Object json() throws Json.ParseException {
            return Json.parse(body, 32);
        }
    }

    public final List<Received> received = new ArrayList<>();
    volatile List<Object> rules = new ArrayList<>();
    volatile String etag = "\"v1\"";
    final Map<String, Integer> status = new ConcurrentHashMap<>();
    final Map<String, Map<String, String>> headers = new ConcurrentHashMap<>();
    volatile String forced = "{\"error\":{\"code\":\"forced\",\"message\":\"test\"}}"; // the body for the status asked for
    volatile String cohortBody = "{\"flags\":{}}";
    volatile long delayMs;
    private final HttpServer server;
    public final String url;

    public FakeIngest() throws IOException {
        server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        server.setExecutor(Executors.newCachedThreadPool(r -> {
            Thread t = new Thread(r, "fake-ingest");
            t.setDaemon(true);
            return t;
        }));
        server.createContext("/", this::handle);
        server.start();
        url = "http://127.0.0.1:" + server.getAddress().getPort();
    }

    private void handle(HttpExchange ex) throws IOException {
        byte[] raw;
        try (InputStream in = ex.getRequestBody()) {
            raw = in.readAllBytes();
        }
        if ("gzip".equalsIgnoreCase(ex.getRequestHeaders().getFirst("content-encoding"))) {
            try (InputStream gz = new GZIPInputStream(new ByteArrayInputStream(raw))) {
                raw = gz.readAllBytes();
            }
        }
        Map<String, String> h = new ConcurrentHashMap<>();
        for (Map.Entry<String, List<String>> e : ex.getRequestHeaders().entrySet()) {
            h.put(e.getKey().toLowerCase(Locale.ROOT), String.join(",", e.getValue()));
        }
        String path = ex.getRequestURI().getRawPath();
        String query = ex.getRequestURI().getRawQuery();
        synchronized (received) {
            received.add(new Received(ex.getRequestMethod(), path, query == null ? "" : query, h,
                    new String(raw, StandardCharsets.UTF_8)));
            received.notifyAll();
        }
        if (delayMs > 0) {
            try {
                Thread.sleep(delayMs);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
        }
        Integer code = status.get(path);
        if (code != null) {
            for (Map.Entry<String, String> e : headers.getOrDefault(path, Map.of()).entrySet()) {
                ex.getResponseHeaders().add(e.getKey(), e.getValue());
            }
            send(ex, code, forced);
            return;
        }
        if (path.equals("/v1/flags/rules")) {
            if (etag.equals(h.get("if-none-match"))) {
                ex.sendResponseHeaders(304, -1);
                ex.close();
                return;
            }
            ex.getResponseHeaders().add("etag", etag);
            send(ex, 200, Json.write(Map.of("flags", rules)));
        } else if (path.equals("/v1/flags")) {
            send(ex, 200, cohortBody);
        } else if (path.startsWith("/api/")) {
            send(ex, 200, "{\"id\":\"x\"}");
        } else {
            send(ex, 202, "{\"accepted\":1}");
        }
    }

    private static void send(HttpExchange ex, int code, String body) throws IOException {
        byte[] b = body.getBytes(StandardCharsets.UTF_8);
        ex.getResponseHeaders().add("content-type", "application/json");
        ex.sendResponseHeaders(code, b.length);
        try (OutputStream out = ex.getResponseBody()) {
            out.write(b);
        }
    }

    public List<Received> at(String path) {
        synchronized (received) {
            List<Received> out = new ArrayList<>();
            for (Received r : received) if (r.path.equals(path)) out.add(r);
            return out;
        }
    }

    public List<Received> waitFor(String path, int count, long timeoutMs) throws InterruptedException {
        long deadline = System.currentTimeMillis() + timeoutMs;
        synchronized (received) {
            while (true) {
                List<Received> found = at(path);
                if (found.size() >= count) return found;
                long left = deadline - System.currentTimeMillis();
                if (left <= 0) throw new AssertionError("expected " + count + " in " + path + ", got " + found.size());
                received.wait(left);
            }
        }
    }

    public List<Received> waitFor(String path) throws InterruptedException {
        return waitFor(path, 1, 5000);
    }

    /** The items of every JSON list that arrived at {@code path}. */
    @SuppressWarnings("unchecked")
    public List<Map<String, Object>> items(String path) throws Json.ParseException {
        List<Map<String, Object>> out = new ArrayList<>();
        for (Received r : at(path)) out.addAll((List<Map<String, Object>>) r.json());
        return out;
    }

    /** The errors (the events in the Sentry envelope) that arrived. */
    @SuppressWarnings("unchecked")
    public List<Map<String, Object>> errors() throws Json.ParseException {
        List<Map<String, Object>> out = new ArrayList<>();
        for (Received r : at("/api/1/envelope/")) {
            String[] lines = r.body.split("\n", -1);
            if (lines.length >= 3) out.add((Map<String, Object>) Json.parse(lines[2], 64));
        }
        return out;
    }

    /** The spans (OTLP's {@code resourceSpans}) that arrived. */
    @SuppressWarnings("unchecked")
    public List<Map<String, Object>> spans() throws Json.ParseException {
        List<Map<String, Object>> out = new ArrayList<>();
        for (Received r : at("/v1/traces")) {
            Map<String, Object> body = (Map<String, Object>) Json.parse(r.body, 64);
            for (Object rs : (List<Object>) body.get("resourceSpans")) {
                for (Object ss : (List<Object>) ((Map<String, Object>) rs).get("scopeSpans")) {
                    out.addAll((List<Map<String, Object>>) ((Map<String, Object>) ss).get("spans"));
                }
            }
        }
        return out;
    }

    /** A metric point that arrived, without OTLP's nesting. */
    public static final class Point {
        public final String name;
        /** {@code gauge}, {@code sum} or {@code histogram}. */
        public final String kind;
        public final String unit;
        public final Map<String, String> labels;
        /** The point, as it came. */
        public final Map<String, Object> data;
        /** The {@code sum}, the {@code gauge} or the {@code histogram} it came in. */
        public final Map<String, Object> metric;
        public final Map<String, String> resource;

        Point(String name, String kind, String unit, Map<String, Object> data, Map<String, Object> metric, Map<String, String> resource) {
            this.name = name;
            this.kind = kind;
            this.unit = unit;
            this.labels = attributes(data.get("attributes"));
            this.data = data;
            this.metric = metric;
            this.resource = resource;
        }

        @Override
        public String toString() {
            return name + labels;
        }
    }

    @SuppressWarnings("unchecked")
    private static Map<String, String> attributes(Object list) {
        Map<String, String> out = new java.util.TreeMap<>();
        for (Object o : (List<Object>) list) {
            Map<String, Object> kv = (Map<String, Object>) o;
            out.put((String) kv.get("key"), (String) ((Map<String, Object>) kv.get("value")).get("stringValue"));
        }
        return out;
    }

    /** Every metric point that arrived. */
    @SuppressWarnings("unchecked")
    public List<Point> points() throws Json.ParseException {
        List<Point> out = new ArrayList<>();
        for (Received r : at("/v1/metrics")) {
            for (Object rm : (List<Object>) ((Map<String, Object>) Json.parse(r.body, 64)).get("resourceMetrics")) {
                Map<String, String> resource =
                        attributes(((Map<String, Object>) ((Map<String, Object>) rm).get("resource")).get("attributes"));
                for (Object sm : (List<Object>) ((Map<String, Object>) rm).get("scopeMetrics")) {
                    for (Object o : (List<Object>) ((Map<String, Object>) sm).get("metrics")) {
                        Map<String, Object> m = (Map<String, Object>) o;
                        String kind = m.containsKey("sum") ? "sum" : m.containsKey("gauge") ? "gauge" : "histogram";
                        Map<String, Object> metric = (Map<String, Object>) m.get(kind);
                        for (Object p : (List<Object>) metric.get("dataPoints")) {
                            out.add(new Point((String) m.get("name"), kind, (String) m.getOrDefault("unit", ""),
                                    (Map<String, Object>) p, metric, resource));
                        }
                    }
                }
            }
        }
        return out;
    }

    @Override
    public void close() {
        server.stop(0);
    }
}
