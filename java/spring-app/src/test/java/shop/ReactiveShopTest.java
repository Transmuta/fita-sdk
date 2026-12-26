package shop;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.util.List;
import java.util.Map;
import java.util.concurrent.CompletableFuture;
import org.junit.jupiter.api.Test;
import org.springframework.context.ConfigurableApplicationContext;
import sh.fita.FakeIngest;
import sh.fita.Fita;

/** The same on WebFlux, where a request goes from thread to thread and several share each one. */
@SuppressWarnings("unchecked")
class ReactiveShopTest {
    @Test
    void eachRequestKeepsItsUserFieldsAndStepsAcrossTheThreads() throws Exception {
        try (FakeIngest ingest = new FakeIngest(); Upstream upstream = new Upstream();
                ConfigurableApplicationContext app = ShopTest.start("reactive", ingest, upstream, "--spring.reactor.context-propagation=auto")) {
            int port = Integer.parseInt(app.getEnvironment().getProperty("local.server.port"));
            CompletableFuture<?>[] all = new CompletableFuture<?>[20];
            for (int i = 0; i < all.length; i++) {
                String path = "/checkout/" + (100 + i);
                all[i] = CompletableFuture.runAsync(() -> {
                    try {
                        assertEquals(500, ShopTest.get(port, path));
                    } catch (Exception e) {
                        throw new IllegalStateException(e);
                    }
                });
            }
            CompletableFuture.allOf(all).join();
            assertEquals(200, ShopTest.get(port, "/healthz"));
            Thread.sleep(500);
            Fita.flush(5000);

            for (int i = 0; i < all.length; i++) {
                String order = String.valueOf(100 + i);
                Map<String, Object> e = ShopTest.error(ingest, order);
                assertEquals(Map.of("id", "u_" + order, "email", order + "@example.com"), e.get("user"));
                assertEquals(Map.of("method", "GET", "url", "/checkout/{id}"), e.get("request"));
                assertEquals(List.of("checkout of " + order, "http://127.0.0.1:" + upstream.port + "/charges/" + order + " 402"), ShopTest.steps(e));
                assertTrue(upstream.traceparents.get("/charges/" + order).startsWith("00-"));
            }
            int charges = 0;
            for (Map<String, Object> s : ingest.spans()) {
                assertTrue(!s.toString().contains("healthz"), s.toString());
                if (s.get("name").equals("charge")) {
                    charges++;
                    assertEquals(2L, ((Number) ((Map<String, Object>) s.get("status")).get("code")).longValue());
                }
            }
            assertEquals(all.length, charges);
            assertEquals(all.length, ingest.errors().stream().filter(e -> "charges".equals(e.get("monitor_slug")) && "error".equals(e.get("status"))).count(), "a heartbeat for each run");
        }
    }
}
