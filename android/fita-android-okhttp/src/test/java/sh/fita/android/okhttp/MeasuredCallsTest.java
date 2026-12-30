package sh.fita.android.okhttp;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.File;
import java.io.IOException;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.TimeUnit;
import okhttp3.Cache;
import okhttp3.CacheControl;
import okhttp3.Call;
import okhttp3.OkHttpClient;
import okhttp3.Request;
import okhttp3.Response;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;
import sh.fita.android.FitaOptions;
import sh.fita.android.LocalServer;
import sh.fita.android.Recorder;

/** The app's calls as requests of the device's traces, in a real OkHttp and against a server on the machine itself. */
class MeasuredCallsTest {
    @TempDir File tmp;
    LocalServer server;
    Recorder fita;
    final List<String> received = new CopyOnWriteArrayList<>();
    final Request.Builder request = new Request.Builder();

    @BeforeEach
    void start() throws Exception {
        server = new LocalServer(r -> {
            received.add(String.valueOf(r.headers.get("traceparent")));
            if (r.path.startsWith("/slow")) {
                try {
                    Thread.sleep(1500);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                }
            }
            LocalServer.Reply reply = new LocalServer.Reply(r.path.startsWith("/broken") ? 503 : 200, "ok");
            if (r.path.startsWith("/kept")) reply.header("cache-control", "max-age=60");
            return reply;
        });
        record(1.0);
    }

    void record(double rate) throws Exception {
        if (fita != null) fita.close();
        fita = new Recorder(new File(tmp, "fita" + rate), new FitaOptions(), rate);
        assertTrue(fita.asked());
    }

    @AfterEach
    void stop() throws Exception {
        fita.close();
        server.close();
    }

    String url(String host, String path) {
        return "http://" + host + ":" + server.port + path;
    }

    static OkHttpClient.Builder client(String... targets) {
        return new OkHttpClient.Builder().addInterceptor(new FitaInterceptor(targets));
    }

    static int code(OkHttpClient client, Request request) throws IOException {
        try (Response r = client.newCall(request).execute()) {
            r.body().string();
            return r.code();
        }
    }

    List<Object> all(String key) throws Exception {
        List<Object> out = new ArrayList<>();
        for (Map<String, Object> s : fita.spans()) out.add(s.get(key));
        return out;
    }

    @Test
    void theSpanOfACallToATargetIsTheOneInItsHeader() throws Exception {
        assertEquals(200, code(client("127.0.0.1").build(), request.url(url("127.0.0.1", "/orders/7?token=abc")).build()));
        assertEquals(1, fita.spans().size());
        Map<String, Object> span = fita.spans().get(0);
        assertEquals("00-" + span.get("traceId") + "-" + span.get("spanId") + "-01", received.get(0));
        assertEquals("GET /orders/7", span.get("name"));
        assertEquals("200", span.get("http.response.status_code"));
    }

    @Test
    void anotherAddressHasASpanAndNoHeader() throws Exception {
        assertEquals(503, code(client().build(), request.url(url("localhost", "/broken")).post(okhttp3.RequestBody.create("x", null)).build()));
        String own = "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01";
        code(client("127.0.0.1").build(), request.url(url("127.0.0.1", "/own")).get().header("traceparent", own).build());
        assertEquals(List.of("null", own), received);
        assertEquals(List.of("POST /broken", "GET /own"), all("name"));
        assertEquals(List.of("503", "200"), all("http.response.status_code"));
    }

    @Test
    void offInFitaOnlyTheHeaderGoes() throws Exception {
        record(0);
        code(client("127.0.0.1").build(), request.url(url("127.0.0.1", "/x")).build());
        assertTrue(received.get(0).matches("00-[0-9a-f]{32}-f17af17a[0-9a-f]{8}-01"), received.get(0));
        assertEquals(List.of(), fita.spans());
    }

    @Test
    void whyACallHadNoAnswer() throws Exception {
        assertThrows(IOException.class, () -> code(client().readTimeout(100, TimeUnit.MILLISECONDS).build(), request.url(url("127.0.0.1", "/slow/read")).build()));
        assertThrows(IOException.class, () -> code(client().callTimeout(200, TimeUnit.MILLISECONDS).build(), request.url(url("127.0.0.1", "/slow/call")).build()));
        Call given = client().build().newCall(request.url(url("127.0.0.1", "/slow/up")).build());
        Thread user = new Thread(() -> {
            try {
                Thread.sleep(200);
            } catch (InterruptedException e) {
                return;
            }
            given.cancel();
        });
        user.start();
        assertThrows(IOException.class, given::execute);
        user.join();
        // nobody listens on the port of a server that closed
        int port;
        try (LocalServer gone = new LocalServer(r -> new LocalServer.Reply(200, ""))) {
            port = gone.port;
        }
        assertThrows(IOException.class, () -> code(client().build(), request.url("http://127.0.0.1:" + port + "/gone").build()));
        assertEquals(List.of("GET /slow/read", "GET /slow/call", "GET /slow/up", "GET /gone"), all("name"));
        assertEquals(List.of("timeout", "timeout", "abort", "network"), all("error.type"));
    }

    @Test
    void whatCameFromTheCacheIsNoRequest() throws Exception {
        OkHttpClient client = client().cache(new Cache(new File(tmp, "cache"), 1 << 20)).build();
        assertEquals(504, code(client, request.url(url("127.0.0.1", "/kept")).cacheControl(CacheControl.FORCE_CACHE).build()));
        Request kept = new Request.Builder().url(url("127.0.0.1", "/kept")).build();
        assertEquals(200, code(client, kept));
        assertEquals(200, code(client, kept));
        assertEquals(1, received.size());
        assertEquals(List.of("GET /kept"), all("name"));
    }

    @Test
    void anErrorOfTheAppsOwnInterceptorPassesAndIsNoRequest() throws Exception {
        OkHttpClient client = client().addInterceptor(chain -> {
            throw new IllegalStateException("the app's");
        }).build();
        assertThrows(IllegalStateException.class, () -> code(client, request.url(url("127.0.0.1", "/x")).build()));
        assertEquals(List.of(), fita.spans());
    }
}
