package sh.fita.android;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static sh.fita.android.ClientTest.KEY;
import static sh.fita.android.ClientTest.map;
import static sh.fita.android.Fakes.eventually;

import java.io.File;
import java.net.SocketTimeoutException;
import java.net.UnknownHostException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;
import sh.fita.android.Fakes.FakePlatform;
import sh.fita.android.Fakes.FakeTransport;

/** The device's traces in a whole client: what Fita says of them, consent, the queue, and what goes. */
@SuppressWarnings("unchecked")
class TracesTest {
    @TempDir File tmp;
    final List<Client> clients = new ArrayList<>();
    FakeTransport net = new FakeTransport();
    FakePlatform phone;

    @AfterEach
    void close() {
        for (Client c : clients) c.close(0);
    }

    static FitaOptions options() {
        return new FitaOptions().key(KEY).host("http://127.0.0.1:9");
    }

    Client client(Double traces, FitaOptions options) {
        net.traces = traces;
        phone = new FakePlatform(new File(tmp, "fita"));
        Client c = new Client(phone, net);
        clients.add(c);
        assertTrue(c.init(options));
        return c;
    }

    /** Already with Fita's answer. */
    Client on(double rate) throws Exception {
        return answered(client(rate, options()));
    }

    Client answered(Client c) throws Exception {
        int before = net.asked.get();
        assertTrue(before > 0 || eventually(() -> net.asked.get() > 0));
        c.flush(3000);
        Thread.sleep(50); // the answer goes from one thread to the other
        c.flush(3000);
        return c;
    }

    static void get(Client c, String url, int status) {
        FitaBridge.Call call = c.request("GET", url);
        if (call != null) call.answered(status);
    }

    List<Object> names(Client c) throws Exception {
        c.flush(3000);
        List<Object> out = new ArrayList<>();
        for (Map<String, Object> s : net.spans()) out.add(s.get("name"));
        return out;
    }

    File folder() {
        return new File(tmp, "fita/spans");
    }

    int stored() {
        String[] files = folder().list();
        return files == null ? 0 : files.length;
    }

    // ----- what goes -----

    @Test
    void aRequestGoesWithItsOwnIdsAndNothingPersonal() throws Exception {
        Client c = on(1);
        c.screen("order/8123");
        FitaBridge.Call call = c.request("POST", "https://ana:password@example.com/users/ana@example.com/pay?token=qwerty#top");
        String[] parts = call.traceparent().split("-");
        Thread.sleep(5);
        call.answered(201);
        call.failed(new UnknownHostException("x"), false); // only the first end counts
        c.flush(3000);
        assertEquals(1, net.spans().size());
        Map<String, Object> span = net.spans().get(0);
        assertEquals(parts[1], span.get("traceId"));
        assertEquals(parts[2], span.get("spanId"));
        assertTrue(parts[2].startsWith("f17af17a"));
        assertEquals("POST /users/[redacted]/pay", span.get("name"));
        assertEquals("https://example.com/users/[redacted]/pay", span.get("url.full"));
        assertEquals("/order/:id", span.get("fita.page"));
        assertEquals("201", span.get("http.response.status_code"));
        assertEquals(c.session(), span.get("session.id"));
        long start = Long.parseLong((String) span.get("startTimeUnixNano"));
        assertTrue(Math.abs(start / 1_000_000 - System.currentTimeMillis()) < 60_000);
        assertTrue(Long.parseLong((String) span.get("endTimeUnixNano")) - start >= 5_000_000);
        String body = net.to("/v1/traces").get(0).body;
        for (String secret : new String[] {"ana", "password", "qwerty", "/8123"}) assertFalse(body.contains(secret), body);
    }

    @Test
    void theAppIsOnTopOfTheSpans() throws Exception {
        Client c = answered(client(1.0, options().service("shop " + "x".repeat(400)).release("2.14.1").env("staging")));
        get(c, "https://api.example.com/", 200);
        c.flush(3000);
        Fakes.Sent sent = net.to("/v1/traces").get(0);
        assertEquals("Bearer " + KEY, sent.headers.get("authorization"));
        Map<String, Object> top = ((List<Map<String, Object>>) ((Map<String, Object>) sent.json()).get("resourceSpans")).get(0);
        Map<String, Object> app = map();
        for (Map<String, Object> a : (List<Map<String, Object>>) ((Map<String, Object>) top.get("resource")).get("attributes")) {
            app.put((String) a.get("key"), ((Map<String, Object>) a.get("value")).get("stringValue"));
        }
        assertEquals(300, ((String) app.remove("service.name")).length());
        assertEquals(map("fita.device", "app", "service.version", "2.14.1", "deployment.environment.name", "staging", "os.name", "Android"), app);
    }

    @Test
    void whyThereWasNoAnswer() throws Exception {
        Client c = on(1);
        c.request("GET", "https://api.example.com/a").failed(new SocketTimeoutException(), false);
        c.request("GET", "https://api.example.com/b").failed(new java.io.IOException("Canceled"), true);
        phone.offline = true;
        c.request("GET", "https://api.example.com/c").failed(new UnknownHostException("x"), false);
        get(c, "ftp://example.com/x", 200); // not HTTP: no span
        c.flush(3000);
        List<Object> kinds = new ArrayList<>();
        for (Map<String, Object> s : net.spans()) kinds.add(s.get("error.type") + " " + s.get("status"));
        assertEquals(List.of("timeout {code=2}", "abort null", "offline {code=2}"), kinds);
    }

    @Test
    void theStartAndTheScreens() throws Exception {
        Client c = on(1);
        c.started(true, 1000, 2240, 2300, null);
        c.started(false, 1000, 1180, 1180, null);
        c.screen("orders");
        c.screenBegan(5000);
        c.appeared("orders/8123");
        assertEquals(List.of("app.start cold", "app.start warm"), names(c), "without its drawing, a screen has no end");
        Map<String, Object> cold = net.spans().get(0);
        long took = Long.parseLong((String) cold.get("endTimeUnixNano")) - Long.parseLong((String) cold.get("startTimeUnixNano"));
        assertEquals(1_240_000_000L, took);
    }

    @Test
    void theAppsBeforeSendSeesThem() throws Exception {
        List<Object> seen = Collections.synchronizedList(new ArrayList<>());
        Client c = answered(client(1.0, options().beforeSend(item -> {
            seen.add(item.get("type"));
            Map<String, Object> attributes = (Map<String, Object>) ((Map<String, Object>) item.get("data")).get("attributes");
            if (((String) attributes.get("url.full")).endsWith("/health")) return null;
            attributes.put("note", "Bearer abcdefgh12345678");
            return item;
        })));
        get(c, "https://api.example.com/health", 200);
        get(c, "https://api.example.com/orders", 200);
        assertEquals(List.of("GET /orders"), names(c));
        assertEquals("Bearer [redacted]", net.spans().get(0).get("note"));
        assertEquals(List.of("span", "span"), seen);
    }

    // ----- how much -----

    @Test
    void atZeroNothingIsMeasuredNorKept() throws Exception {
        assertTrue(folder().mkdirs());
        Files.write(new File(folder(), System.currentTimeMillis() - 5000 + "-0123abcd-1-1.json").toPath(), "{}".getBytes(StandardCharsets.UTF_8));
        Client c = on(0);
        assertNull(c.request("GET", "https://api.example.com/"));
        c.started(true, 0, 1, 1, null);
        assertEquals(List.of(), names(c));
        assertEquals(0, stored(), "what was left from when they were on");
    }

    @Test
    void theFailedOnesAlwaysGoAndTheOthersByTheDraw() throws Exception {
        Client c = on(0.000001);
        for (int i = 0; i < 50; i++) get(c, "https://api.example.com/ok", 200);
        c.request("GET", "https://api.example.com/aborted").failed(null, true);
        get(c, "https://api.example.com/broken", 503);
        assertEquals(List.of("GET /broken"), names(c));
    }

    @Test
    void whatHappensBeforeTheAnswerWaitsForIt() throws Exception {
        net.offline = true;
        Client c = client(1.0, options());
        for (int i = 0; i < Tracer.MAX_HELD + 5; i++) get(c, "https://api.example.com/" + i, 200);
        Thread.sleep(100);
        assertEquals(0, stored());
        net.offline = false; // it is asked again after 1 s
        assertTrue(eventually(() -> net.asked.get() >= 2));
        Thread.sleep(50);
        assertEquals(Tracer.MAX_HELD, names(c).size());
    }

    @Test
    void theAnswerIsGoodForTheNextLaunchToo() throws Exception {
        Client c = on(1);
        c.close(1000);
        Client next = client(0.0, options()); // Fita changed its mind, and it is not time to ask
        get(next, "https://api.example.com/", 200);
        assertTrue(eventually(() -> {
            next.flush(1000);
            return !net.to("/v1/traces").isEmpty();
        }));
        next.foreground();
        assertEquals(1, net.asked.get());
        next.close(1000);
        // past its 5 minutes, it is asked again
        String file = new Store(new File(tmp, "fita")).read("app");
        String at = file.replaceAll(".*\"at\":([0-9]+).*", "$1");
        new Store(new File(tmp, "fita")).write("app", file.replace(at, Long.toString(Long.parseLong(at) - 300_001)));
        Client last = client(0.0, options());
        assertTrue(eventually(() -> net.asked.get() == 2));
        assertTrue(eventually(() -> last.request("GET", "https://api.example.com/") == null));
    }

    private static double rate(Object answer) {
        return AppSettings.rate(AppSettings.part(answer, "traces").get("sample_rate"));
    }

    @Test
    void anAnswerThatCannotBeReadOrIsOutOfRangeIsOff() throws Exception {
        for (Object bad : new Object[] {null, "all", map(), map("traces", "all"), map("traces", map("sample_rate", "1")), map("traces", map("sample_rate", 2)), map("traces", map("sample_rate", -1))}) {
            assertEquals(0.0, rate(bad), String.valueOf(bad));
        }
        assertEquals(1.0, rate(map("traces", map("sample_rate", 1L))));
    }

    @Test
    void aRefusalTurnsThemOffUntilTheNextLaunch() throws Exception {
        for (int status : new int[] {401, 403, 404, 302}) {
            net = new FakeTransport();
            net.tracesStatus = status;
            Client c = client(1.0, options());
            get(c, "https://api.example.com/", 200);
            assertTrue(eventually(() -> c.request("GET", "https://api.example.com/") == null), "status " + status);
            c.foreground();
            assertEquals(1, net.asked.get());
            assertEquals(List.of(), names(c));
        }
    }

    @Test
    void aBusyFitaIsAskedAgain() throws Exception {
        net.tracesStatus = 503;
        Client c = client(1.0, options());
        get(c, "https://api.example.com/", 200);
        assertTrue(eventually(() -> net.asked.get() == 1));
        net.tracesStatus = 200;
        assertTrue(eventually(() -> net.asked.get() == 2));
        assertTrue(eventually(() -> {
            c.flush(500);
            return !net.to("/v1/traces").isEmpty();
        }));
    }

    @Test
    void theProjectThatDoesNotTakeThemTurnsThemOff() throws Exception {
        net.results.put("/v1/traces", new Transport.Result(false, false, -1, 403, "public_key"));
        Client c = on(1);
        get(c, "https://api.example.com/", 200);
        c.flush(3000);
        assertTrue(eventually(() -> c.request("GET", "https://api.example.com/") == null));
        assertFalse(phone.printedText().contains("traces"), "turned off in Fita, it is no mistake of the app's: " + phone.printedText());
        c.log("info", "the rest goes on", null);
        assertTrue(c.flush(3000));
        assertEquals(1, net.items("/v1/logs").size());
    }

    @Test
    void offInTheCodeNobodyAsksAndNothingIsLeft() throws Exception {
        assertTrue(folder().mkdirs());
        Files.write(new File(folder(), "old.json").toPath(), new byte[] {1});
        Client c = client(1.0, options().traces(false));
        assertNull(c.tracing());
        assertNull(c.request("GET", "https://api.example.com/"));
        c.screenBegan(1);
        c.watchDrawing(null, 1);
        c.foreground();
        c.background();
        c.consent(false);
        c.consent(true);
        assertTrue(c.flush(3000));
        assertTrue(eventually(() -> stored() == 0));
        assertEquals(0, net.asked.get());
    }

    // ----- consent -----

    @Test
    void withoutConsentNobodyAsksAndNothingIsMeasured() throws Exception {
        Client c = client(1.0, options().consent("pending"));
        assertNull(c.request("GET", "https://api.example.com/"));
        c.foreground();
        Thread.sleep(50);
        assertEquals(0, net.asked.get());
        c.consent(true);
        answered(c);
        get(c, "https://api.example.com/yes", 200);
        assertEquals(List.of("GET /yes"), names(c));
    }

    @Test
    void consentWithdrawnTakesBackWhatDidNotLeave() throws Exception {
        Client c = on(1);
        net.offline = true;
        get(c, "https://api.example.com/first", 200);
        c.flush(200);
        assertEquals(1, stored());
        FitaBridge.Call open = c.request("GET", "https://api.example.com/open");
        c.consent(false);
        assertEquals(0, stored());
        open.answered(503); // it began before, and ends without consent
        net.offline = false;
        assertEquals(List.of(), names(c));
        c.consent(true);
        get(c, "https://api.example.com/again", 200);
        assertEquals(List.of("GET /again"), names(c));
    }

    @Test
    void consentWithdrawnBeforeTheAnswerTakesBackWhatWaitedForIt() throws Exception {
        net.offline = true;
        Client c = client(1.0, options());
        get(c, "https://api.example.com/before", 503);
        c.consent(false);
        c.flush(100);
        net.offline = false;
        c.consent(true);
        assertTrue(eventually(() -> net.asked.get() >= 2));
        Thread.sleep(50);
        assertEquals(List.of(), names(c));
    }

    // ----- the queue -----

    @Test
    void offlineTheyWaitOnTheDeviceForTheNextLaunchAndForFitasAnswer() throws Exception {
        Client c = on(1);
        net.offline = true;
        get(c, "https://api.example.com/tunnel", 200);
        c.background();
        c.close(100);
        assertEquals(1, stored());
        // the next launch does not know yet if Fita still wants them
        new Store(new File(tmp, "fita")).delete("traces");
        Client next = client(1.0, options());
        next.flush(200);
        assertEquals(1, stored());
        net.offline = false;
        assertTrue(eventually(() -> {
            next.flush(500);
            return !net.to("/v1/traces").isEmpty();
        }));
        assertEquals(List.of("GET /tunnel"), names(next));
        assertEquals(0, stored());
    }

    @Test
    void aCrashKeepsThemAndNeverWaitsForThem() throws Exception {
        Client c = on(1);
        net.results.put("/v1/traces", Transport.RETRY);
        get(c, "https://api.example.com/last", 200);
        assertTrue(eventually(() -> {
            c.uncaught(new RuntimeException("closes the app"));
            return stored() == 1;
        }));
        assertFalse(net.errors().isEmpty());
    }

    @Test
    void aRequestHasAtMostAHundredAndFitsInFitas64Kb() throws Exception {
        Client c = on(1);
        String path = "/" + "word/".repeat(180);
        for (int i = 0; i < 150; i++) {
            get(c, "https://api.example.com" + path + i, 200);
            if (i % 50 == 0) c.flush(0);
        }
        assertEquals(150, names(c).size());
        for (Fakes.Sent s : net.to("/v1/traces")) assertTrue(s.body.getBytes(StandardCharsets.UTF_8).length <= 65_536);
        Set<Object> ids = new HashSet<>();
        for (Map<String, Object> s : net.spans()) ids.add(s.get("traceId"));
        assertEquals(150, ids.size());
    }

    @Test
    void theBridgeOfAnotherSdkNeverTraces() throws Exception {
        FitaOptions o = options();
        o.hybrid = true;
        Client c = client(1.0, o);
        assertNull(c.tracing());
        c.flush(100);
        assertEquals(0, net.asked.get());
    }

    @Test
    void closedItMeasuresNothing() throws Exception {
        Client c = on(1);
        FitaBridge.Call open = c.request("GET", "https://api.example.com/");
        assertNotNull(open);
        c.close(1000);
        open.answered(200);
        assertNull(c.request("GET", "https://api.example.com/"));
        assertTrue(net.to("/v1/traces").isEmpty());
    }
}
