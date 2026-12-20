package sh.fita.android.okhttp;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Paths;
import java.util.List;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.Response;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import sh.fita.android.LocalServer;

/** The interceptor in a real OkHttp, against a server on the machine itself. */
class FitaInterceptorTest {
    LocalServer server;
    int port;
    final List<String> received = new CopyOnWriteArrayList<>();

    @BeforeEach
    void start() throws Exception {
        server = new LocalServer(r -> {
            received.add(String.valueOf(r.headers.get("traceparent")));
            return new LocalServer.Reply(200, "");
        });
        port = server.port;
    }

    @AfterEach
    void stop() throws Exception {
        server.close();
    }

    String call(OkHttpClient client, String url, String traceparent) throws Exception {
        Request.Builder b = new Request.Builder().url(url);
        if (traceparent != null) b.header("traceparent", traceparent);
        try (Response r = client.newCall(b.build()).execute()) {
            assertEquals(200, r.code());
        }
        return received.get(received.size() - 1);
    }

    @Test
    void theTraceparentOnlyGoesToTheAppsHosts() throws Exception {
        OkHttpClient client = new OkHttpClient.Builder().addInterceptor(new FitaInterceptor("127.0.0.1")).build();
        String sent = call(client, "http://127.0.0.1:" + port + "/api/order", null);
        assertTrue(sent.matches("00-[0-9a-f]{32}-[0-9a-f]{16}-01"), sent);
        // another host (the same server, by another name) does not receive it
        assertEquals("null", call(client, "http://localhost:" + port + "/api/order", null));
        // the traceparent the app already set goes as it came
        String own = "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01";
        assertEquals(own, call(client, "http://127.0.0.1:" + port + "/api/order", own));
    }

    @Test
    void aWildcardDomainMatchesWhatIsBelowItAndNothingElse() {
        FitaInterceptor i = new FitaInterceptor(List.of("*.shop.com", "API.example.com", "*", ""));
        assertTrue(i.allowed("api.shop.com"));
        assertTrue(i.allowed("a.b.shop.com"));
        assertFalse(i.allowed("shop.com"));
        assertFalse(i.allowed("myshop.com"));
        assertTrue(i.allowed("api.example.com"));
        assertFalse(i.allowed("in-br.fita.sh"));
        assertFalse(new FitaInterceptor().allowed("api.shop.com"));
        assertFalse(i.allowed(null));
    }

    /** The device's mark, from the contract: by it, Fita knows that the server's request is a root. */
    private static String prefix() throws Exception {
        byte[] raw = Files.readAllBytes(Paths.get(System.getProperty("fita.contract"), "browser.json"));
        Matcher m = Pattern.compile("\"span_id_prefix\"\\s*:\\s*\"([0-9a-f]{8})\"").matcher(new String(raw, StandardCharsets.UTF_8));
        assertTrue(m.find(), "the contract says the mark");
        return m.group(1);
    }

    @Test
    void theSpanIdCarriesTheContractsMark() throws Exception {
        OkHttpClient client = new OkHttpClient.Builder().addInterceptor(new FitaInterceptor("127.0.0.1")).build();
        String sent = call(client, "http://127.0.0.1:" + port + "/api/order", null);
        assertTrue(sent.matches("00-[0-9a-f]{32}-" + prefix() + "[0-9a-f]{8}-01"), sent);
        // the rest of the span id and the trace id are random, and never all zeros
        for (int i = 0; i < 2000; i++) {
            String[] parts = FitaInterceptor.traceparent().split("-");
            assertFalse(parts[1].matches("0+"), parts[1]);
            assertTrue(parts[2].startsWith(prefix()) && !parts[2].endsWith("00000000"), parts[2]);
        }
    }

    @Test
    void eachCallHasANewTrace() {
        assertFalse(FitaInterceptor.traceparent().equals(FitaInterceptor.traceparent()));
    }
}
