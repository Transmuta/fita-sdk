package app;

import static org.junit.jupiter.api.Assertions.assertEquals;

import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.Map;
import org.junit.jupiter.api.Test;
import org.springframework.boot.SpringApplication;
import org.springframework.context.ConfigurableApplicationContext;
import org.springframework.context.support.GenericApplicationContext;
import org.springframework.util.ClassUtils;
import sh.fita.FakeIngest;
import sh.fita.Fita;

/** WebFlux on Netty, which tells when the caller gives up: the request counts, without the status. */
class ReactiveNettyTest {
    // the class's package changed from Spring Boot 3 to 4
    static Class<?> netty() {
        String old = "org.springframework.boot.web.embedded.netty.NettyReactiveWebServerFactory";
        return ClassUtils.resolveClassName(ClassUtils.isPresent(old, null) ? old
                : "org.springframework.boot.reactor.netty.NettyReactiveWebServerFactory", null);
    }

    @Test
    void theOneWhoLeftBeforeTheAnswerCountsWithoutTheStatus() throws Exception {
        try (FakeIngest ingest = new FakeIngest()) {
            SpringApplication spring = new SpringApplication(App.class);
            spring.addInitializers(c -> ((GenericApplicationContext) c).registerBean(netty()));
            try (ConfigurableApplicationContext app = spring.run("--server.port=0", "--spring.main.web-application-type=reactive",
                    "--fita.key=fita_br_sec_test1234567890", "--fita.host=" + ingest.url)) {
                int port = Integer.parseInt(app.getEnvironment().getProperty("local.server.port"));
                assertEquals(200, Http.get(port, "/rx/orders/88231", false));
                assertEquals(500, Http.get(port, "/rx/crash", false));
                try (Socket s = new Socket("127.0.0.1", port)) {
                    s.getOutputStream().write("GET /rx/slow/1 HTTP/1.1\r\nHost: x\r\n\r\n".getBytes(StandardCharsets.US_ASCII));
                    Thread.sleep(500);
                }
                Thread.sleep(500);
                Fita.flush(5000);
            }
            assertEquals(Map.of("GET /rx/orders/{id} 200", 1L, "GET /rx/crash 500", 1L, "GET /rx/slow/{id} null", 1L),
                    ServletTest.measured(ingest));
        }
    }
}
