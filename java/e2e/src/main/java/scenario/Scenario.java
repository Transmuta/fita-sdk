package scenario;

import io.opentelemetry.api.GlobalOpenTelemetry;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.SpanKind;
import io.opentelemetry.api.trace.StatusCode;
import io.opentelemetry.api.trace.Tracer;
import io.opentelemetry.context.Context;
import io.opentelemetry.context.Scope;
import io.opentelemetry.context.propagation.TextMapGetter;
import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import java.io.IOException;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.logging.Logger;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.context.ConfigurableApplicationContext;
import org.springframework.context.annotation.Bean;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RestController;
import org.springframework.web.filter.OncePerRequestFilter;
import sh.fita.Fita;
import sh.fita.FitaOptions;
import sh.fita.MetricType;
import sh.fita.RedactOptions;
import sh.fita.tracing.FitaTracing;

/**
 * The end-to-end test scenario (e2e/README.md): a Spring Boot app with Fita's starter (which measures the
 * requests), tracing and OpenTelemetry, as a customer's app would run. Everything comes from the environment:
 * FITA_KEY, FITA_HOST, FITA_SERVICE and FITA_RELEASE (the code of the run).
 */
@SpringBootApplication
public class Scenario {

    static final String RUN = Objects.toString(System.getenv("FITA_RELEASE"), "");
    static final List<String> PROBLEMS = new ArrayList<>();
    static final Logger LOG = Logger.getLogger("scenario");

    static synchronized void expect(String what, Object got, Object want) {
        if (!Objects.equals(got, want)) PROBLEMS.add(what + ": got " + got + ", expected " + want);
    }

    /** The app's error, caused by another one. */
    static final class GatewayException extends RuntimeException {
        private static final long serialVersionUID = 1L;

        GatewayException(String message, Throwable cause) {
            super(message, cause);
        }
    }

    static void charge() {
        try {
            throw new IllegalStateException("database timeout");
        } catch (IllegalStateException cause) {
            throw new GatewayException("gateway down " + RUN, cause);
        }
    }

    /** The user's work, inside a request the app itself receives. */
    static void checkout() {
        Fita.withUser("u_4932", () -> {
            expect("new-checkout", Fita.flag("new-checkout", false), true);
            expect("internal-limit", Fita.flag("internal-limit", false), true);
            Fita.identify("u_4932", Map.of("email", "ana@example.com", "company", "Shop X"));
            Fita.track("purchased", Map.of("revenue", 129.9, "order", 88231));
            // an emoji split in half, in the same batch: if it left broken, Fita would reject the whole request
            Fita.info("broken \ud83d", Map.of("field \ud83d", "\ude00"));
            Fita.track("broken \ud83d", Map.of("field", "\ud83d"));
            Fita.info("charging order", Map.of("order", 88231, "password", "must-not-leak", "cpf", "529.982.247-25",
                    "prompt_tokens", 812, "hasPassword", true, "token_count", 3, "reset_token", 482913));
            LOG.info("order 88231 confirmed");
            // a structured logger's line: its own message, level and fields (contract/log-lines.json)
            LOG.info("{\"message\":\"payment queued\",\"severity\":\"warning\",\"gateway\":\"pix\"}");
            // a span of the app itself, without an error: with the rate 0, it arrives along with the error's trace
            GlobalOpenTelemetry.getTracer("scenario").spanBuilder("check stock").startSpan().end();
            // two calls become a single point, with the sum
            for (int i = 0; i < 2; i++) {
                Fita.metric("orders.paid", 1, Map.of("gateway", "pix", "password", "must-not-leak"), MetricType.COUNTER);
            }
            Fita.metric("queue.emails", 7);
            Fita.metric("charge.duration", 0.2, Map.of(), MetricType.HISTOGRAM, "s");
            try {
                charge();
            } catch (GatewayException err) {
                String id = Fita.captureError(err, Map.of("order", 88231));
                expect("error id", id != null && id.matches("[0-9a-f]{32}"), true);
            }
        });
    }

    /**
     * Both requests on a single route, with the step in the URL: what has to reach the metrics is the template
     * ({@code /v1/{step}}), and never the URL ({@code /v1/checkout}).
     */
    @RestController
    static class Routes {
        /** The health probe, failing: even with an error, the routine does not become a trace (contract/routine.json). */
        @GetMapping("/healthz")
        ResponseEntity<Void> health() {
            Fita.info("health probed");
            return ResponseEntity.status(503).build();
        }

        @GetMapping("/v1/{step}")
        ResponseEntity<Void> step(@PathVariable("step") String step) {
            if (step.equals("checkout")) {
                checkout();
                return ResponseEntity.status(502).build();
            }
            // no error and not sampled: it does not become a trace, but the log carries the trace_id
            Fita.info("stock checked");
            return ResponseEntity.ok().build();
        }
    }

    @Bean
    Traced traced() {
        return new Traced();
    }

    static int get(HttpClient caller, String url) {
        try {
            HttpRequest request = HttpRequest.newBuilder(URI.create(url)).timeout(Duration.ofSeconds(10)).build();
            return caller.send(request, HttpResponse.BodyHandlers.discarding()).statusCode();
        } catch (IOException e) {
            PROBLEMS.add("the request " + url + " was not sent: " + e);
            return 0;
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            PROBLEMS.add("the request " + url + " was interrupted");
            return 0;
        }
    }

    /**
     * The server span of each request, through the OpenTelemetry API, as a library instrumentation would do: the
     * app uses neither Micrometer Tracing nor the javaagent.
     */
    static final class Traced extends OncePerRequestFilter {
        private final Tracer tracer = GlobalOpenTelemetry.getTracer("scenario.http");
        private static final TextMapGetter<HttpServletRequest> HEADERS = new TextMapGetter<>() {
            @Override
            public Iterable<String> keys(HttpServletRequest carrier) {
                return Collections.list(carrier.getHeaderNames());
            }

            @Override
            public String get(HttpServletRequest carrier, String key) {
                return carrier == null ? null : carrier.getHeader(key);
            }
        };

        @Override
        protected void doFilterInternal(HttpServletRequest request, HttpServletResponse response, FilterChain chain)
                throws IOException, ServletException {
            Context parent = GlobalOpenTelemetry.getPropagators().getTextMapPropagator().extract(Context.current(), request, HEADERS);
            String method = request.getMethod();
            Span span = tracer.spanBuilder(method + " " + request.getRequestURI()).setParent(parent).setSpanKind(SpanKind.SERVER)
                    .setAttribute("http.request.method", method)
                    .setAttribute("url.path", request.getRequestURI())
                    .setAttribute("url.scheme", request.getScheme())
                    .setAttribute("server.address", request.getServerName())
                    .setAttribute("server.port", (long) request.getServerPort())
                    .startSpan();
            if (request.getQueryString() != null) span.setAttribute("url.query", request.getQueryString());
            try (Scope s = span.makeCurrent()) {
                chain.doFilter(request, response);
                int status = response.getStatus();
                span.setAttribute("http.response.status_code", (long) status);
                if (status >= 500) span.setStatus(StatusCode.ERROR);
            } catch (IOException | ServletException | RuntimeException e) {
                span.recordException(e);
                span.setStatus(StatusCode.ERROR);
                throw e;
            } finally {
                span.end();
            }
        }
    }

    public static void main(String[] args) throws Exception {
        // tracing turns on before the SDK: what is born before init waits for it
        FitaTracing tracing = FitaTracing.start();
        // a name that looks like a credential's and isn't one: the app lets it through (contract/redact.json, version 2)
        Fita.init(new FitaOptions().redact(new RedactOptions().allow("token_count")));

        expect("flag before the rules", Fita.flag("new-checkout", false), false);
        expect("ready", Fita.ready(5000), true);

        ConfigurableApplicationContext app = SpringApplication.run(Scenario.class, "--server.address=127.0.0.1", "--server.port=0",
                "--spring.main.banner-mode=off");
        int status;
        int probe;
        int quiet;
        try {
            // no proxy: the call is to the machine itself
            HttpClient caller = HttpClient.newBuilder().proxy(HttpClient.Builder.NO_PROXY).connectTimeout(Duration.ofSeconds(10)).build();
            String base = "http://127.0.0.1:" + app.getEnvironment().getProperty("local.server.port");
            status = get(caller, base + "/v1/checkout?token=must-not-leak");
            probe = get(caller, base + "/healthz");
            quiet = get(caller, base + "/v1/stock");
        } finally {
            app.close();
        }
        expect("the request responded", status, 502);
        expect("the health probe responded", probe, 503);
        expect("the request without an error responded", quiet, 200);

        expect("close", Fita.close(10_000), true);
        tracing.shutdown();

        if (!PROBLEMS.isEmpty()) {
            System.err.println("the scenario failed:");
            for (String p : PROBLEMS) System.err.println("  " + p);
            System.exit(2);
        }
    }
}
