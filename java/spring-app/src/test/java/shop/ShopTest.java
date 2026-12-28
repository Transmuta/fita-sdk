package shop;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.TreeSet;
import java.util.regex.Pattern;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.Test;
import org.springframework.boot.SpringApplication;
import org.springframework.context.ConfigurableApplicationContext;
import sh.fita.FakeIngest;
import sh.fita.Fita;

/** What belongs to each request in Spring MVC: its fields, its steps, its calls to other services and what nobody asked for. */
@SuppressWarnings("unchecked")
class ShopTest {
    static final HttpClient HTTP = HttpClient.newBuilder().proxy(HttpClient.Builder.NO_PROXY).build();
    static FakeIngest ingest;
    static Upstream upstream;
    static ConfigurableApplicationContext app;

    static int get(int port, String path) throws Exception {
        return HTTP.send(HttpRequest.newBuilder(URI.create("http://127.0.0.1:" + port + path)).build(), HttpResponse.BodyHandlers.discarding())
                .statusCode();
    }

    static ConfigurableApplicationContext start(String type, FakeIngest ingest, Upstream upstream, String... more) {
        List<String> args = new ArrayList<>(List.of("--server.port=0", "--spring.main.web-application-type=" + type,
                "--fita.key=fita_br_sec_test1234567890", "--fita.host=" + ingest.url, "--fita.trace-propagation-targets=127.0.0.1",
                "--management.tracing.sampling.probability=1.0", "--fita.sample-rate=1", "--upstream=http://127.0.0.1:" + upstream.port));
        args.addAll(List.of(more));
        return SpringApplication.run(Shop.class, args.toArray(new String[0]));
    }

    @BeforeAll
    static void start() throws Exception {
        ingest = new FakeIngest();
        upstream = new Upstream();
        app = start("servlet", ingest, upstream);
        int port = Integer.parseInt(app.getEnvironment().getProperty("local.server.port"));
        assertEquals(500, get(port, "/checkout/7"));
        assertEquals(500, get(port, "/checkout/8"));
        assertEquals(500, get(port, "/later/9"));
        assertEquals(200, get(port, "/healthz"));
        assertEquals(200, get(port, "/app.js"));
        Thread.sleep(500); // the scheduled method and the end of the spans
        Fita.flush(5000);
    }

    @AfterAll
    static void stop() {
        if (app != null) app.close();
        upstream.close();
        ingest.close();
    }

    static Map<String, Object> error(FakeIngest ingest, String piece) throws Exception {
        Map<String, Object> found = null;
        for (Map<String, Object> e : ingest.errors()) {
            if (e.containsKey("monitor_slug")) continue; // a heartbeat, which goes to the same address
            List<Map<String, Object>> values = (List<Map<String, Object>>) ((Map<String, Object>) e.get("exception")).get("values");
            Map<?, ?> extra = (Map<?, ?>) e.getOrDefault("extra", Map.of());
            // the whole number of the order: the port of the upstream, in the same text, may have it inside (39111)
            boolean written = Pattern.compile("(?<!\\d)" + Pattern.quote(piece) + "(?!\\d)").matcher(String.valueOf(values.get(values.size() - 1).get("value"))).find();
            if (!written && !piece.equals(extra.get("order"))) continue;
            assertNull(found, "only once: " + piece);
            found = e;
        }
        assertNotNull(found, piece);
        return found;
    }

    static List<String> steps(Map<String, Object> event) {
        List<String> out = new ArrayList<>();
        Map<String, Object> crumbs = (Map<String, Object>) event.get("breadcrumbs");
        for (Map<String, Object> s : crumbs == null ? List.<Map<String, Object>>of() : (List<Map<String, Object>>) crumbs.get("values")) {
            Object data = s.get("data");
            out.add(data == null ? String.valueOf(s.get("message")) : ((Map<?, ?>) data).get("url") + " " + ((Map<?, ?>) data).get("status_code"));
        }
        return out;
    }

    static Map<String, Object> attributes(Map<String, Object> span) {
        Map<String, Object> out = new java.util.TreeMap<>();
        for (Object kv : (List<Object>) span.get("attributes")) {
            Map<String, Object> m = (Map<String, Object>) kv;
            out.put((String) m.get("key"), ((Map<String, Object>) m.get("value")).values().iterator().next());
        }
        return out;
    }

    @Test
    void theErrorGoesWithTheRouteTheFieldsAndTheStepsOfItsOwnRequest() throws Exception {
        String host = "http://127.0.0.1:" + upstream.port;
        for (String order : List.of("7", "8")) {
            Map<String, Object> e = error(ingest, order);
            assertEquals(Map.of("method", "GET", "url", "/checkout/{id}"), e.get("request"));
            assertEquals(order, ((Map<?, ?>) e.get("extra")).get("order"));
            List<String> steps = steps(e);
            assertEquals("checkout of " + order, steps.get(0));
            assertEquals(List.of(host + "/stock/" + order + " 200", host + "/prices/[redacted] 200",
                    host.replace("127.0.0.1", "localhost") + "/partner 200", host + "/coupons 200", host + "/charges/" + order + " 402"),
                    steps.subList(1, steps.size()), "each call once, and none with the query");
        }
    }

    @Test
    void theCallsGiveTheTraceOnlyToTheTargets() {
        assertEquals("", upstream.traceparents.get("/partner"));
        assertEquals("", upstream.traceparents.get("/stock/7"), "the app's own RestTemplate, which Spring does not trace");
        for (String path : List.of("/prices/4111111111111111", "/coupons", "/charges/7")) {
            assertTrue(upstream.traceparents.get(path).startsWith("00-"), path);
        }
    }

    @Test
    void noAddressLeavesWithTheTokenOrTheCard() throws Exception {
        for (FakeIngest.Received r : ingest.at("/v1/traces")) {
            assertFalse(r.body.contains("token=abc") || r.body.contains("4111111111111111"), r.body);
        }
    }

    @Test
    void theProbeAndTheStaticFileAreNeitherATraceNorAMetric() throws Exception {
        TreeSet<String> measured = new TreeSet<>();
        for (FakeIngest.Point p : ingest.points()) if (p.name.equals("http.server.request.duration")) measured.add(p.labels.get("http.route"));
        assertEquals(List.of("/checkout/{id}", "/later/{id}"), new ArrayList<>(measured));
        int servers = 0;
        for (Map<String, Object> s : ingest.spans()) {
            assertFalse(attributes(s).toString().contains("healthz") || attributes(s).toString().contains("app.js"), s.toString());
            if (s.get("name").toString().startsWith("http get /checkout")) servers++;
        }
        assertEquals(2, servers);
    }

    @Test
    void theErrorOfAnAnswerThatEndsOnAnotherThreadGoesToo() throws Exception {
        Map<String, Object> e = error(ingest, "after the thread");
        assertEquals(Map.of("method", "GET", "url", "/later/{id}"), e.get("request"));
        assertEquals(List.of("later 9"), steps(e));
    }

    @Test
    void theScheduledMethodSendsItsErrorAndEachRunHasItsOwnSteps() throws Exception {
        for (int run = 1; run <= 2; run++) {
            Map<String, Object> e = error(ingest, "sweep " + run + " failed");
            List<Map<String, Object>> values = (List<Map<String, Object>>) ((Map<String, Object>) e.get("exception")).get("values");
            assertEquals(Map.of("type", "spring.scheduled", "handled", false), values.get(values.size() - 1).get("mechanism"));
            assertEquals(List.of("sweep " + run), steps(e));
        }
    }

    @Test
    void theEventHasTheRouteAsItsPage() throws Exception {
        List<Map<String, Object>> events = ingest.items("/v1/events");
        assertFalse(events.isEmpty());
        for (Map<String, Object> e : events) if ("checkout started".equals(e.get("name"))) assertEquals("/checkout/{id}", e.get("path"));
    }
}
