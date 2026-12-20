package app;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.Test;
import org.springframework.boot.SpringApplication;
import org.springframework.context.ConfigurableApplicationContext;
import sh.fita.FakeIngest;
import sh.fita.Fita;

/**
 * The same app on WebFlux (on Tomcat, which is on the classpath; Netty is {@link ReactiveNettyTest}), with
 * Reactor's automatic context propagation.
 */
@SuppressWarnings("unchecked")
class ReactiveTest {
    static FakeIngest ingest;
    static ConfigurableApplicationContext app;

    @BeforeAll
    static void start() throws Exception {
        ingest = new FakeIngest();
        app = SpringApplication.run(App.class, "--server.port=0", "--spring.main.web-application-type=reactive",
                "--spring.reactor.context-propagation=auto", "--fita.key=fita_br_sec_test1234567890",
                "--fita.host=" + ingest.url, "--management.tracing.sampling.probability=1.0");
        int port = Integer.parseInt(app.getEnvironment().getProperty("local.server.port"));
        assertEquals(200, Http.get(port, "/rx/order", true));
        assertEquals(500, Http.get(port, "/rx/crash", true));
        assertEquals(404, Http.get(port, "/rx/404", false));
        assertEquals(200, Http.get(port, "/rx/orders/88231?token=x", false));
        assertEquals(404, Http.get(port, "/nothing/88232", false));
        Thread.sleep(500);
        Fita.flush(5000);
    }

    @Test
    void eachRequestIsMeasuredOnceByTheRouteTemplate() throws Exception {
        assertEquals(Map.of("GET /rx/order 200", 1L, "GET /rx/crash 500", 1L, "GET /rx/404 404", 1L, "GET /rx/orders/{id} 200", 1L,
                "GET null 404", 1L), ServletTest.measured(ingest));
        assertTrue(ServletTest.seconds(ingest, "/rx/orders/{id}") >= 0.04);
    }

    @AfterAll
    static void stop() {
        if (app != null) app.close();
        ingest.close();
    }

    @Test
    void thePersonGoesAcrossTheReactorThreads() throws Exception {
        List<Map<String, Object>> found = new ArrayList<>();
        for (Map<String, Object> l : ingest.items("/v1/logs")) if (((String) l.get("message")).startsWith("reactive order")) found.add(l);
        assertEquals(1, found.size());
        assertTrue(((String) found.get(0).get("message")).contains("boundedElastic"), "on another thread");
        assertEquals("u_4932", found.get(0).get("user_id"));
    }

    @Test
    void theErrorThatEscapesGoesOnceAndThe404DoesNot() throws Exception {
        List<String> messages = new ArrayList<>();
        for (Map<String, Object> e : ingest.errors()) {
            List<Map<String, Object>> values = (List<Map<String, Object>>) ((Map<String, Object>) e.get("exception")).get("values");
            messages.add((String) values.get(values.size() - 1).get("value"));
        }
        assertEquals(List.of("crashed in reactive"), messages);
    }
}
