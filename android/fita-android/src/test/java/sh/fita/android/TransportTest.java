package sh.fita.android;

import static org.junit.jupiter.api.Assertions.assertArrayEquals;
import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CopyOnWriteArrayList;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

/** The real sending, through HttpURLConnection, against a server on the machine itself. */
class TransportTest {
    LocalServer server;
    String url;
    final List<byte[]> bodies = new CopyOnWriteArrayList<>();
    final List<String> encodings = new CopyOnWriteArrayList<>();
    final List<String> paths = new CopyOnWriteArrayList<>();

    @BeforeEach
    void start() throws IOException {
        server = new LocalServer(r -> {
            bodies.add(r.body);
            encodings.add(String.valueOf(r.headers.get("content-encoding")));
            paths.add(r.path);
            switch (r.path) {
                case "/redirect":
                    return new LocalServer.Reply(307, "").header("location", "https://other.example.com/v1/logs");
                case "/slow":
                    return new LocalServer.Reply(429, "{}").header("retry-after", "7");
                case "/rejected":
                    return new LocalServer.Reply(403, "{\"error\":{\"code\":\"product_not_in_plan\"}}");
                case "/down":
                    return new LocalServer.Reply(503, "{}");
                case "/large":
                    return new LocalServer.Reply(200, "x".repeat(5000));
                default:
                    return new LocalServer.Reply(202, "{}");
            }
        });
        url = "http://127.0.0.1:" + server.port;
    }

    @AfterEach
    void stop() throws IOException {
        server.close();
    }

    static Map<String, String> headers() {
        Map<String, String> h = new LinkedHashMap<>();
        h.put("authorization", "Bearer fita_br_pub_test1234567890");
        h.put("content-type", "application/json");
        return h;
    }

    @Test
    void sendsAndCompressesFrom1KBUp() throws Exception {
        Transport t = new Transport();
        assertTrue(t.send(url + "/v1/logs", headers(), "[]".getBytes(StandardCharsets.UTF_8)).ok);
        byte[] big = ("[\"" + "a".repeat(4000) + "\"]").getBytes(StandardCharsets.UTF_8);
        assertTrue(t.send(url + "/v1/logs", headers(), big).ok);
        assertEquals("null", encodings.get(0));
        assertEquals("gzip", encodings.get(1));
        assertArrayEquals(big, Fakes.gunzip(bodies.get(1)));
    }

    @Test
    void doesNotFollowTheRedirectAndDoesNotRepeat() {
        Transport.Result r = new Transport().send(url + "/redirect", headers(), new byte[] {'[', ']'});
        assertFalse(r.ok);
        assertFalse(r.retry);
        assertEquals("redirect", r.code);
        assertEquals(List.of("/redirect"), paths);
    }

    @Test
    void asksWithoutFollowingTheRedirectNorReadingWhatIsTooLong() throws Exception {
        Transport t = new Transport();
        Transport.Response ok = t.get(url + "/v1/app?key=x", 100);
        assertEquals(202, ok.status);
        assertArrayEquals(new byte[] {'{', '}'}, ok.body);
        assertEquals(307, t.get(url + "/redirect", 100).status);
        assertNull(t.get(url + "/large", 100).body);
        assertEquals(5000, t.get(url + "/large", 5000).body.length);
        assertEquals(List.of("/v1/app?key=x", "/redirect", "/large", "/large"), paths);
        // port 9 is closed. The one of a server that has just closed may be another program's by now
        assertThrows(IOException.class, () -> t.get("http://127.0.0.1:9/v1/app", 100));
    }

    @Test
    void retriesOn429And5xxAndHonorsRetryAfter() {
        Transport.Result slow = new Transport().send(url + "/slow", headers(), new byte[] {'[', ']'});
        assertTrue(slow.retry);
        assertEquals(7.0, slow.retryAfter);
        assertTrue(new Transport().send(url + "/down", headers(), new byte[] {'[', ']'}).retry);
        Transport.Result refused = new Transport().send(url + "/rejected", headers(), new byte[] {'[', ']'});
        assertFalse(refused.retry);
        assertEquals("product_not_in_plan", refused.code);
    }

    @Test
    void withoutAServerItIsRetried() {
        // port 9 (discard) is closed: the connection is refused, as when offline
        assertTrue(new Transport().send("http://127.0.0.1:9/v1/logs", headers(), new byte[] {'[', ']'}).retry);
    }

    @Test
    void theResponseHasACap() throws Exception {
        assertNull(new Transport().call(url + "/large", headers(), new byte[] {'{', '}'}, 1024).body);
        assertEquals(5000, new Transport().call(url + "/large", headers(), new byte[] {'{', '}'}, 8192).body.length);
    }

    @Test
    void retryAfterAsADateAndWithACap() {
        assertEquals(-1, Transport.retryAfter(null));
        assertEquals(-1, Transport.retryAfter("no idea"));
        assertEquals(300.0, Transport.retryAfter("99999"));
        assertEquals(-1, Transport.retryAfter("Wed, 21 Oct 2015 07:28:00 GMT"));
        double future = Transport.retryAfter(new java.text.SimpleDateFormat("EEE, dd MMM yyyy HH:mm:ss zzz", java.util.Locale.US)
                .format(new java.util.Date(System.currentTimeMillis() + 60_000)));
        assertTrue(future > 50 && future <= 61, String.valueOf(future));
    }
}
