package app;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.Test;
import org.springframework.boot.SpringApplication;
import org.springframework.context.ConfigurableApplicationContext;
import sh.fita.FakeIngest;
import sh.fita.Fita;

/**
 * The real Spring MVC app (Tomcat, Spring Security, Logback, Micrometer Tracing with OpenTelemetry), with Fita
 * only through the starter and the properties, against the fake ingest.
 */
@SuppressWarnings("unchecked")
class ServletTest {
    static FakeIngest ingest;
    static ConfigurableApplicationContext app;
    static int port;

    @BeforeAll
    static void start() throws Exception {
        ingest = new FakeIngest();
        app = SpringApplication.run(App.class, "--server.port=0", "--spring.main.web-application-type=servlet",
                "--spring.application.name=shop", "--fita.key=fita_br_sec_test1234567890", "--fita.host=" + ingest.url,
                "--fita.log-level=debug", "--management.tracing.sampling.probability=1.0");
        port = Integer.parseInt(app.getEnvironment().getProperty("local.server.port"));
        assertEquals(200, Http.get(port, "/order", true));
        assertEquals(500, Http.get(port, "/crash", false));
        assertEquals(502, Http.get(port, "/handled", true));
        assertEquals(502, Http.get(port, "/captured", false));
        assertEquals(404, Http.get(port, "/not-found", false));
        assertEquals(404, Http.get(port, "/status-404", false));
        assertEquals(401, Http.get(port, "/private", false));
        assertEquals(200, Http.get(port, "/orders/88231?token=must-not-leak", false));
        assertEquals(200, Http.get(port, "/orders/88232", false));
        assertEquals(200, Http.get(port, "/later/88233", false));
        assertEquals(404, Http.get(port, "/later-crash/88234", false));
        assertEquals(404, Http.get(port, "/nothing/88235", false));
        Thread.sleep(500); // the @Async task and the end of the spans
        Fita.flush(5000);
    }

    @AfterAll
    static void stop() {
        if (app != null) app.close();
        ingest.close();
    }

    /** The requests measured: "METHOD route status" and how many. */
    static Map<String, Long> measured(FakeIngest ingest) throws Exception {
        Map<String, Long> out = new java.util.TreeMap<>();
        for (FakeIngest.Point p : ingest.points()) {
            if (!p.name.equals("http.server.request.duration")) continue;
            assertEquals("histogram", p.kind);
            assertEquals("s", p.unit);
            String key = p.labels.get("http.request.method") + " " + p.labels.get("http.route") + " " + p.labels.get("http.response.status_code");
            out.merge(key, ((Number) p.data.get("count")).longValue(), Long::sum);
        }
        return out;
    }

    static double seconds(FakeIngest ingest, String route) throws Exception {
        for (FakeIngest.Point p : ingest.points()) {
            if (route.equals(p.labels.get("http.route"))) return ((Number) p.data.get("sum")).doubleValue();
        }
        throw new AssertionError("without the route " + route);
    }

    @Test
    void eachRequestIsMeasuredOnceByTheRouteTemplateAndNeverByTheAddress() throws Exception {
        assertEquals(Map.ofEntries(
                Map.entry("GET /order 200", 1L), Map.entry("GET /crash 500", 1L), Map.entry("GET /handled 502", 1L),
                Map.entry("GET /captured 502", 1L), Map.entry("GET /not-found 404", 1L), Map.entry("GET /status-404 404", 1L),
                // Spring Security rejected it before there was a route
                Map.entry("GET null 401", 1L),
                Map.entry("GET /orders/{id} 200", 2L), Map.entry("GET /later/{id} 200", 1L),
                Map.entry("GET /later-crash/{id} 404", 1L), Map.entry("GET null 404", 1L)), measured(ingest));
        assertTrue(seconds(ingest, "/orders/{id}") >= 0.06, "both, with the 30 ms wait");
        assertTrue(seconds(ingest, "/later/{id}") >= 0.06, "until the async response ends");
        // the order number loose in the body proves nothing: a time or a duration may have it by chance
        for (FakeIngest.Point p : ingest.points()) assertTrue(p.labels.values().stream().noneMatch(v -> v.contains("8823")), p.toString());
        for (FakeIngest.Received r : ingest.at("/v1/metrics")) assertTrue(!r.body.contains("/8823") && !r.body.contains("token"), r.body);
    }

    static List<Map<String, Object>> logs(String prefix) throws Exception {
        List<Map<String, Object>> out = new ArrayList<>();
        for (Map<String, Object> l : ingest.items("/v1/logs")) if (((String) l.get("message")).startsWith(prefix)) out.add(l);
        return out;
    }

    @Test
    void theStartupLogAlreadyGoesBecauseTheSdkStartsBeforeTheContext() throws Exception {
        assertTrue(!logs("Started ").isEmpty(), "the startup log");
        assertEquals("shop", logs("Started ").get(0).get("service"), "the service from spring.application.name");
    }

    @Test
    void theLogOfTheRequestGoesWithTheSpringSecurityPersonMdcAndPairsOnce() throws Exception {
        List<Map<String, Object>> found = logs("order 88231 confirmed");
        assertEquals(1, found.size(), "only once");
        Map<String, Object> l = found.get(0);
        assertEquals("u_4932", l.get("user_id"));
        assertEquals("88231", l.get("order"));
        assertEquals("new", l.get("gateway"));
        assertEquals("app.App", l.get("logger"));
        assertNotNull(l.get("trace_id"), "the log inside the request's trace");
        List<Map<String, Object>> jul = logs("through JUL");
        assertEquals(1, jul.size(), "JUL, through Spring Boot's bridge, only once");
        assertEquals("u_4932", jul.get(0).get("user_id"));
    }

    @Test
    void theAsyncTaskCarriesThePerson() throws Exception {
        List<Map<String, Object>> found = logs("task for order 88231");
        assertEquals(1, found.size());
        assertEquals("u_4932", found.get(0).get("user_id"));
        assertTrue(!((String) found.get(0).get("message")).contains("http-nio"), "it ran on another thread");
    }

    @Test
    void eachErrorThatBecomesA5xxGoesOnceAndThe4xxDoNot() throws Exception {
        List<String> messages = new ArrayList<>();
        Map<String, Map<String, Object>> byMessage = new java.util.HashMap<>();
        for (Map<String, Object> e : ingest.errors()) {
            List<Map<String, Object>> values = (List<Map<String, Object>>) ((Map<String, Object>) e.get("exception")).get("values");
            String m = (String) values.get(values.size() - 1).get("value");
            messages.add(m);
            byMessage.put(m, e);
        }
        java.util.Collections.sort(messages);
        assertEquals(List.of("captured by the app", "gateway down", "unhandled crash"), messages);
        Map<String, Object> handled = byMessage.get("gateway down");
        assertEquals(Map.of("id", "u_4932"), handled.get("user"));
        List<Map<String, Object>> values = (List<Map<String, Object>>) ((Map<String, Object>) handled.get("exception")).get("values");
        assertEquals(Map.of("type", "spring", "handled", false), values.get(values.size() - 1).get("mechanism"));
        assertNull(byMessage.get("unhandled crash").get("user"), "no login, no user");
        List<Map<String, Object>> captured = (List<Map<String, Object>>) ((Map<String, Object>) byMessage.get("captured by the app")
                .get("exception")).get("values");
        assertEquals(Map.of("type", "generic", "handled", true), captured.get(0).get("mechanism"), "the app's, and not the filter's");
    }

    @Test
    void theSpansGoThroughTheSpringProviderWithThePersonAndOnlyOnce() throws Exception {
        List<Map<String, Object>> spans = ingest.spans();
        assertTrue(!spans.isEmpty(), "the Micrometer Tracing spans, through Fita's processor");
        Set<String> ids = new HashSet<>();
        for (Map<String, Object> s : spans) assertTrue(ids.add((String) s.get("spanId")), "a single OpenTelemetry: no span twice");
        String trace = (String) logs("order 88231 confirmed").get(0).get("trace_id");
        boolean person = false;
        for (Map<String, Object> s : spans) {
            if (!trace.equals(s.get("traceId"))) continue;
            for (Object kv : (List<Object>) s.get("attributes")) {
                Map<String, Object> m = (Map<String, Object>) kv;
                if ("enduser.id".equals(m.get("key")) && Map.of("stringValue", "u_4932").equals(m.get("value"))) person = true;
            }
        }
        assertTrue(person, "the user on the request's span");
        assertTrue(io.opentelemetry.api.GlobalOpenTelemetry.get().getTracerProvider() != null);
    }
}
