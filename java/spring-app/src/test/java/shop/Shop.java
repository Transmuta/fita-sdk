package shop;

import java.time.Duration;
import java.util.Map;
import java.util.concurrent.Callable;
import java.util.concurrent.atomic.AtomicInteger;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.boot.autoconfigure.condition.ConditionalOnWebApplication;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.scheduling.annotation.EnableScheduling;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.security.config.annotation.web.builders.HttpSecurity;
import org.springframework.security.config.web.server.ServerHttpSecurity;
import org.springframework.security.web.SecurityFilterChain;
import org.springframework.security.web.server.SecurityWebFilterChain;
import org.springframework.stereotype.Component;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RestController;
import org.springframework.web.client.RestClient;
import org.springframework.web.client.RestTemplate;
import org.springframework.web.reactive.function.client.WebClient;
import reactor.core.publisher.Mono;
import sh.fita.Fita;
import sh.fita.spring.FitaReactor;

/** A shop that calls another service, has a scheduled job, a health probe and a static file. */
@SpringBootApplication
@EnableScheduling
@SuppressWarnings("removal") // RestTemplate: Spring Boot 4.2 marks it, and apps still use it
public class Shop {
    static final Logger LOG = LoggerFactory.getLogger(Shop.class);

    @Bean
    RestTemplate restTemplate(@Value("${upstream}") String url) {
        RestTemplate client = new RestTemplate();
        client.setUriTemplateHandler(new org.springframework.web.util.DefaultUriBuilderFactory(url));
        return client;
    }

    @Component
    static class Job {
        static final AtomicInteger RUNS = new AtomicInteger();

        @Scheduled(fixedDelay = 100)
        void sweep() {
            int run = RUNS.incrementAndGet();
            if (run > 2) return;
            LOG.info("sweep {}", run);
            throw new IllegalStateException("sweep " + run + " failed");
        }
    }

    @Configuration(proxyBeanMethods = false)
    @ConditionalOnWebApplication(type = ConditionalOnWebApplication.Type.SERVLET)
    static class Servlet {
        @Bean
        SecurityFilterChain security(HttpSecurity http) throws Exception {
            return http.authorizeHttpRequests(a -> a.anyRequest().permitAll()).csrf(c -> c.disable()).build();
        }
    }

    @Configuration(proxyBeanMethods = false)
    @ConditionalOnWebApplication(type = ConditionalOnWebApplication.Type.REACTIVE)
    static class Reactive {
        @Bean
        SecurityWebFilterChain security(ServerHttpSecurity http) {
            return http.authorizeExchange(a -> a.anyExchange().permitAll()).csrf(c -> c.disable()).build();
        }
    }

    @RestController
    @ConditionalOnWebApplication(type = ConditionalOnWebApplication.Type.SERVLET)
    static class Routes {
        private final RestTemplate template;
        private final RestClient client;
        private final WebClient reactive;
        private final String upstream;

        Routes(RestTemplate template, RestClient.Builder client, WebClient.Builder reactive, @Value("${upstream}") String upstream) {
            this.template = template;
            this.client = client.baseUrl(upstream).build();
            this.reactive = reactive.baseUrl(upstream).build();
            this.upstream = upstream;
        }

        @GetMapping("/healthz")
        String health() {
            return "ok";
        }

        @GetMapping("/app.js")
        String script() {
            return "1";
        }

        @GetMapping("/checkout/{id}")
        String checkout(@PathVariable("id") String id) {
            Fita.withFields(Map.of("order", id), () -> {
                LOG.info("checkout of {}", id);
                template.getForObject("/stock/{id}?token=abc", String.class, id);
                client.get().uri("/prices/4111111111111111").retrieve().toBodilessEntity();
                client.get().uri(upstream.replace("127.0.0.1", "localhost") + "/partner").retrieve().toBodilessEntity();
                reactive.get().uri("/coupons").retrieve().toBodilessEntity().block(Duration.ofSeconds(5));
                Fita.track("checkout started");
                client.get().uri("/charges/{id}", id).retrieve().toBodilessEntity();
            });
            return "ok";
        }

        @GetMapping("/later/{id}")
        Callable<String> later(@PathVariable("id") String id) {
            LOG.info("later {}", id);
            return () -> {
                throw new IllegalStateException("after the thread");
            };
        }
    }

    @RestController
    @ConditionalOnWebApplication(type = ConditionalOnWebApplication.Type.REACTIVE)
    static class ReactiveRoutes {
        private final WebClient client;

        ReactiveRoutes(WebClient.Builder client, @Value("${upstream}") String upstream) {
            this.client = client.baseUrl(upstream).build();
        }

        @GetMapping("/healthz")
        Mono<String> health() {
            return Mono.just("ok");
        }

        @GetMapping("/checkout/{id}")
        Mono<String> checkout(@PathVariable("id") String id) {
            Mono<String> work = Mono.delay(Duration.ofMillis(20))
                    .doOnNext(x -> LOG.info("checkout of {}", id))
                    .then(client.get().uri("/charges/{id}", id).retrieve().toBodilessEntity())
                    .thenReturn("ok");
            return FitaReactor.withUser("u_" + id, Map.of("email", id + "@example.com"),
                    FitaReactor.withFields(Map.of("order", id), FitaReactor.span("charge", Map.of("step", 1), FitaReactor.withHeartbeat("charges", work))));
        }
    }
}
