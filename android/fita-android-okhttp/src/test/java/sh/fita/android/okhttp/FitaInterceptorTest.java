package sh.fita.android.okhttp;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Paths;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import okhttp3.HttpUrl;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.Response;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import sh.fita.android.ContractFile;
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
        assertTrue(i.allowed(url("https://api.shop.com/")));
        assertTrue(i.allowed(url("https://a.b.shop.com/")));
        assertFalse(i.allowed(url("https://shop.com/")));
        assertFalse(i.allowed(url("https://myshop.com/")));
        assertTrue(i.allowed(url("https://api.example.com/")));
        assertFalse(i.allowed(url("https://in-br.fita.sh/")));
        assertFalse(new FitaInterceptor().allowed(url("https://api.shop.com/")));
    }

    static HttpUrl url(String url) {
        return HttpUrl.get(url);
    }

    /** contract/targets.json, whose rule is the server's: here, {@code *} is not a target (nor in the other SDKs of a device). */
    @Test
    @SuppressWarnings("unchecked")
    void theTargetsAreTheContracts() throws Exception {
        int ran = 0;
        for (Map<String, Object> c : (List<Map<String, Object>>) ContractFile.read("targets.json").get("cases")) {
            List<Object> targets = new ArrayList<>();
            for (Object t : (List<Object>) c.get("targets")) targets.add(t instanceof Map ? Pattern.compile((String) ((Map<String, Object>) t).get("regex")) : t);
            if (targets.contains("*")) continue;
            ran++;
            assertEquals(c.get("expected"), new FitaInterceptor(targets).allowed(url((String) c.get("url"))), (String) c.get("name"));
        }
        assertTrue(ran >= 20, "cases: " + ran);
    }

    @Test
    void theOddAddressesOfADevice() {
        // the emulator's host, by address and port, and an expression of the app that never ends
        FitaInterceptor i = new FitaInterceptor(Arrays.asList("10.0.2.2:3000", "[::1]", Pattern.compile("(a|aa)+$"), null, 7));
        assertTrue(i.allowed(url("http://10.0.2.2:3000/x")));
        assertFalse(i.allowed(url("http://10.0.2.2:3001/x")));
        assertTrue(i.allowed(url("http://[::1]:8080/x")));
        assertFalse(i.allowed(url("https://other.site/" + "a".repeat(5000) + "!")));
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
