package sh.fita.tracing;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

import com.sun.net.httpserver.HttpServer;
import io.opentelemetry.api.trace.Span;
import io.opentelemetry.api.trace.SpanKind;
import io.opentelemetry.api.trace.StatusCode;
import io.opentelemetry.context.Scope;
import io.opentelemetry.sdk.trace.SdkTracerProvider;
import java.io.ByteArrayInputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.zip.GZIPInputStream;
import org.junit.jupiter.api.Test;
import sh.fita.Fita;
import sh.fita.FitaOptions;

/** The tracing package with the real main package, against a fake ingest. */
class WithFitaTest {
    static final String RULES = "{\"flags\":[{\"key\":\"new-checkout\",\"kind\":\"toggle\",\"fallback\":\"off\",\"on\":true,"
            + "\"rest\":\"off\",\"variants\":[{\"key\":\"on\",\"value\":\"true\"},{\"key\":\"off\",\"value\":\"false\"}],"
            + "\"rules\":[{\"who\":{\"kind\":\"everyone\"},\"percent\":100,\"split\":{\"on\":100}}]}]}";

    @Test
    void theRequestTheLogAndTheErrorShareTheTraceAndTheSdkSendIsNotTraced() throws Exception {
        List<String[]> got = new ArrayList<>();
        HttpServer server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
        server.createContext("/", ex -> {
            byte[] raw;
            try (InputStream in = ex.getRequestBody()) {
                raw = in.readAllBytes();
            }
            if ("gzip".equals(ex.getRequestHeaders().getFirst("content-encoding"))) {
                try (InputStream gz = new GZIPInputStream(new ByteArrayInputStream(raw))) {
                    raw = gz.readAllBytes();
                }
            }
            synchronized (got) {
                got.add(new String[] {ex.getRequestURI().getPath(), new String(raw, StandardCharsets.UTF_8)});
            }
            byte[] body = ex.getRequestURI().getPath().equals("/v1/flags/rules") ? RULES.getBytes(StandardCharsets.UTF_8) : "{}".getBytes(StandardCharsets.UTF_8);
            ex.sendResponseHeaders(ex.getRequestURI().getPath().startsWith("/api/") ? 200 : body.length > 2 ? 200 : 202, body.length);
            try (OutputStream out = ex.getResponseBody()) {
                out.write(body);
            }
        });
        server.start();
        SdkTracerProvider provider = SdkTracerProvider.builder().addSpanProcessor(FitaTracing.spanProcessor()).build();
        try {
            // a span that ends before init waits for it
            provider.get("app").spanBuilder("before init").startSpan().end();
            Fita.init(new FitaOptions().key("fita_br_sec_test1234567890").host("http://127.0.0.1:" + server.getAddress().getPort())
                    .service("shop").julBridge(false).flushOnExit(false).captureUncaught(false));
            assertTrue(Fita.ready(5000));
            // the names from the contract, in the span, in the event and in the status message
            for (String[] c : names()) {
                Span span = provider.get("names").spanBuilder(c[0]).startSpan();
                span.addEvent(c[0]);
                span.setStatus(StatusCode.ERROR, c[0]);
                span.end();
            }
            // the main package tells the secrets in a query
            provider.get("app").spanBuilder("select").setSpanKind(SpanKind.CLIENT).setAttribute("db.system.name", "postgresql")
                    .setAttribute("db.query.text", "select a from t where b = Bearer 8S-4932-joRpTiLi and token = 8S-4932-joRpTiLi").startSpan().end();
            Span request = provider.get("app").spanBuilder("GET /v1/checkout").setSpanKind(SpanKind.SERVER)
                    .setAttribute("url.query", "token=must-not-leak").startSpan();
            try (Scope s = request.makeCurrent()) {
                Fita.withUser("u_4932", () -> {
                    assertTrue(Fita.flag("new-checkout", false));
                    Fita.info("charging order", Map.of("order", 88231));
                    Fita.captureError(new IllegalStateException("gateway down"));
                });
            } finally {
                request.end();
            }
            assertTrue(Fita.close(5000));
        } finally {
            provider.shutdown();
            server.stop(0);
        }
        String traceId = null;
        String traces = "";
        String logs = "";
        String envelope = "";
        synchronized (got) {
            for (String[] r : got) {
                if (r[0].equals("/v1/traces")) traces += r[1];
                if (r[0].equals("/v1/logs")) logs += r[1];
                if (r[0].startsWith("/api/")) envelope += r[1];
            }
        }
        java.util.regex.Matcher m = java.util.regex.Pattern.compile("\"trace_id\":\"([0-9a-f]{32})\"").matcher(logs);
        assertTrue(m.find(), logs);
        assertTrue(traces.contains("select a from t where b = Bearer [redacted] and token = ?"), traces);
        traceId = m.group(1);
        assertTrue(traces.contains("\"traceId\":\"" + traceId + "\""), traces);
        assertTrue(envelope.contains("\"trace_id\":\"" + traceId + "\""), envelope);
        assertTrue(traces.contains("\"before init\""));
        assertTrue(traces.contains("{\"key\":\"enduser.id\",\"value\":{\"stringValue\":\"u_4932\"}}"), traces);
        assertTrue(traces.contains("{\"key\":\"flag.new-checkout\",\"value\":{\"stringValue\":\"on\"}}"), traces);
        assertTrue(traces.contains("\"code\":2"), traces);
        assertTrue(traces.contains("token=[redacted]"), traces);
        assertTrue(!traces.contains("must-not-leak"), traces);
        assertEquals(1, count(traces, "\"name\":\"GET /v1/checkout\""));
        for (String[] c : names()) {
            assertEquals(2, count(traces, "\"name\":\"" + c[1] + "\""), c[1] + " in the span and in the event: " + traces);
            assertEquals(1, count(traces, "\"message\":\"" + c[1] + "\""), c[1] + " in the status: " + traces);
            if (!c[0].equals(c[1])) assertEquals(0, count(traces, c[0]), traces);
        }
    }

    /** The {@code names} cases of {@code contract/traces.json}: what goes in and what comes out. */
    static List<String[]> names() throws Exception {
        Path file = Paths.get(System.getProperty("fita.contract", "../../contract")).resolve("traces.json");
        String json = new String(Files.readAllBytes(file), StandardCharsets.UTF_8);
        String section = json.substring(json.indexOf("\"names\""), json.indexOf("\"cases\""));
        java.util.regex.Matcher block = java.util.regex.Pattern.compile("\\{[^{}]*\\}").matcher(section);
        List<String[]> out = new ArrayList<>();
        while (block.find()) {
            out.add(new String[] {SamplingTest.field(block.group(), "input", "\"([^\"]*)\""), SamplingTest.field(block.group(), "expected", "\"([^\"]*)\"")});
        }
        assertTrue(out.size() > 3, "the contract has the names: " + out.size());
        return out;
    }

    static int count(String s, String what) {
        int n = 0;
        for (int i = s.indexOf(what); i >= 0; i = s.indexOf(what, i + 1)) n++;
        return n;
    }
}
