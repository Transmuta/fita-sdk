package app;

import java.time.Duration;
import java.util.Map;
import java.util.logging.Logger;
import org.slf4j.LoggerFactory;
import org.slf4j.MDC;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.boot.autoconfigure.condition.ConditionalOnWebApplication;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.http.HttpStatus;
import org.springframework.http.ResponseEntity;
import org.springframework.scheduling.annotation.Async;
import org.springframework.scheduling.annotation.EnableAsync;
import org.springframework.security.config.Customizer;
import org.springframework.security.config.annotation.web.builders.HttpSecurity;
import org.springframework.security.config.web.server.ServerHttpSecurity;
import org.springframework.security.core.userdetails.MapReactiveUserDetailsService;
import org.springframework.security.core.userdetails.User;
import org.springframework.security.core.userdetails.UserDetails;
import org.springframework.security.provisioning.InMemoryUserDetailsManager;
import org.springframework.security.web.SecurityFilterChain;
import org.springframework.security.web.server.SecurityWebFilterChain;
import org.springframework.stereotype.Service;
import org.springframework.web.bind.annotation.ExceptionHandler;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RestController;
import org.springframework.web.server.ResponseStatusException;
import reactor.core.publisher.Mono;
import reactor.core.scheduler.Schedulers;
import sh.fita.Fita;

/** A Spring Boot app like a customer's: Fita's starter and no other Fita in the code, besides captureError. */
@SpringBootApplication
@EnableAsync
public class App {
    static final org.slf4j.Logger LOG = LoggerFactory.getLogger(App.class);

    public static void main(String[] args) {
        SpringApplication.run(App.class, args);
    }

    static UserDetails ana() {
        return User.withUsername("u_4932").password("{noop}secret").roles("CUSTOMER").build();
    }

    /** The app's error, caused by another one. */
    static final class GatewayException extends RuntimeException {
        private static final long serialVersionUID = 1L;

        GatewayException(String message, Throwable cause) {
            super(message, cause);
        }
    }

    static final class NotFound extends RuntimeException {
        private static final long serialVersionUID = 1L;

        NotFound(String message) {
            super(message);
        }
    }

    @Configuration(proxyBeanMethods = false)
    @ConditionalOnWebApplication(type = ConditionalOnWebApplication.Type.SERVLET)
    static class Servlet {
        @Bean
        SecurityFilterChain security(HttpSecurity http) throws Exception {
            http.authorizeHttpRequests(a -> a.requestMatchers("/private").authenticated().anyRequest().permitAll())
                    .httpBasic(Customizer.withDefaults())
                    .csrf(c -> c.disable());
            return http.build();
        }

        @Bean
        InMemoryUserDetailsManager users() {
            return new InMemoryUserDetailsManager(ana());
        }
    }

    @Configuration(proxyBeanMethods = false)
    @ConditionalOnWebApplication(type = ConditionalOnWebApplication.Type.REACTIVE)
    static class Reactive {
        @Bean
        SecurityWebFilterChain security(ServerHttpSecurity http) {
            return http.authorizeExchange(a -> a.anyExchange().permitAll()).httpBasic(Customizer.withDefaults())
                    .csrf(c -> c.disable()).build();
        }

        @Bean
        MapReactiveUserDetailsService users() {
            return new MapReactiveUserDetailsService(ana());
        }
    }

    @Service
    public static class Tasks {
        @Async
        public void later(String order) {
            LOG.info("task for order {} on {}", order, Thread.currentThread().getName());
        }
    }

    @RestController
    @ConditionalOnWebApplication(type = ConditionalOnWebApplication.Type.SERVLET)
    static class Orders {
        private final Tasks tasks;

        Orders(Tasks tasks) {
            this.tasks = tasks;
        }

        @GetMapping("/order")
        String order() {
            MDC.put("order", "88231");
            try {
                LOG.atInfo().addKeyValue("gateway", "new").log("order 88231 confirmed");
                Logger.getLogger("app.jul").info("through JUL");
                tasks.later("88231");
            } finally {
                MDC.remove("order");
            }
            return "ok";
        }

        @GetMapping("/orders/{id}")
        String oneOrder() throws InterruptedException {
            Thread.sleep(30);
            return "ok";
        }

        @GetMapping("/later/{id}")
        java.util.concurrent.Callable<String> afterTheThread() {
            return () -> {
                Thread.sleep(60);
                return "ok";
            };
        }

        @GetMapping("/later-crash/{id}")
        java.util.concurrent.Callable<String> laterCrash() {
            return () -> {
                throw new NotFound("after");
            };
        }

        @GetMapping("/crash")
        String crash() {
            throw new IllegalStateException("unhandled crash");
        }

        @GetMapping("/handled")
        String handled() {
            throw new GatewayException("gateway down", new IllegalStateException("database timeout"));
        }

        @GetMapping("/captured")
        String captured() {
            GatewayException e = new GatewayException("captured by the app", null);
            Fita.captureError(e, Map.of("order", 1));
            throw e;
        }

        @GetMapping("/not-found")
        String notFound() {
            throw new NotFound("order 1");
        }

        @GetMapping("/status-404")
        String status404() {
            throw new ResponseStatusException(HttpStatus.NOT_FOUND, "gone");
        }

        @GetMapping("/private")
        String privateArea() {
            return "ok";
        }

        @ExceptionHandler(GatewayException.class)
        ResponseEntity<String> gateway(GatewayException e) {
            return ResponseEntity.status(502).body("gateway");
        }

        @ExceptionHandler(NotFound.class)
        ResponseEntity<String> notFound(NotFound e) {
            return ResponseEntity.status(404).body("not found");
        }
    }

    @RestController
    @ConditionalOnWebApplication(type = ConditionalOnWebApplication.Type.REACTIVE)
    static class ReactiveOrders {
        @GetMapping("/rx/order")
        Mono<String> order() {
            return Mono.fromCallable(() -> {
                LOG.info("reactive order on {}", Thread.currentThread().getName());
                return "ok";
            }).subscribeOn(Schedulers.boundedElastic());
        }

        @GetMapping("/rx/orders/{id}")
        Mono<String> oneOrder() {
            return Mono.delay(java.time.Duration.ofMillis(40)).map(x -> "ok");
        }

        @GetMapping("/rx/slow/{id}")
        Mono<String> slow() {
            return Mono.delay(java.time.Duration.ofSeconds(30)).map(x -> "ok");
        }

        @GetMapping("/rx/crash")
        Mono<String> crash() {
            // On another thread, and not on the boundedElastic one: Reactor interrupts it when the error goes up, and
            // sometimes Tomcat closes the connection without responding, with or without Fita in the app.
            return Mono.delay(Duration.ofMillis(10)).then(Mono.error(() -> new IllegalStateException("crashed in reactive")));
        }

        @GetMapping("/rx/404")
        Mono<String> missing() {
            return Mono.error(new ResponseStatusException(HttpStatus.NOT_FOUND, "gone"));
        }
    }
}
