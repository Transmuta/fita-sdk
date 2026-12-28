package sh.fita.android;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static sh.fita.android.Fakes.eventually;

import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;
import sh.fita.android.Fakes.FakePlatform;
import sh.fita.android.Fakes.FakeTransport;

@SuppressWarnings("unchecked")
class ClientTest {
    static final String KEY = "fita_br_pub_test1234567890";

    @TempDir
    File tmp;

    final List<Client> clients = new ArrayList<>();
    FakeTransport net = new FakeTransport();
    FakePlatform device;

    Client client(FitaOptions options) {
        if (device == null) device = new FakePlatform(new File(tmp, "fita"));
        Client c = new Client(device, net);
        clients.add(c);
        c.init(options);
        return c;
    }

    Client client() {
        return client(new FitaOptions().key(KEY).host("http://127.0.0.1:9"));
    }

    @AfterEach
    void close() {
        for (Client c : clients) c.close(0);
    }

    static Map<String, Object> map(Object... pairs) {
        Map<String, Object> m = new LinkedHashMap<>();
        for (int i = 0; i + 1 < pairs.length; i += 2) m.put((String) pairs[i], pairs[i + 1]);
        return m;
    }

    // ----- the key and the host -----

    @Test
    void theSecretKeyIsRejectedWithALoudWarning() {
        Client c = client(new FitaOptions().key("fita_br_sec_test1234567890"));
        assertFalse(c.isActive());
        assertTrue(device.printedText().startsWith("6 the SECRET key is in the app's code"), device.printedText());
        c.log("info", "nothing", null);
        assertTrue(net.sent.isEmpty());
    }

    @Test
    void withoutAKeyWithTheApiKeyOrWithRemoteHttpItStaysOff() {
        assertFalse(client(new FitaOptions()).isActive());
        device = null;
        assertFalse(client(new FitaOptions().key("fita_br_api_test1234567890")).isActive());
        device = null;
        assertFalse(client(new FitaOptions().key(KEY).host("http://fita.example.com")).isActive());
        assertTrue(device.printedText().contains("the host must be HTTPS"));
        device = null;
        assertFalse(client(new FitaOptions().key(KEY).enabled(false)).isActive());
    }

    @Test
    void theSecondInitWarnsAndTheFirstStands() {
        Client c = client();
        assertFalse(c.init(new FitaOptions().key(KEY).env("staging")));
        assertTrue(device.printedText().contains("called again"));
    }

    // ----- flags -----

    @Test
    void aFlagAnswersRightAwayAndReadyWaitsForTheUsers() throws Exception {
        net.flagsDelayMs = 200;
        Client c = client();
        assertFalse(c.flag("new-checkout", false));
        assertTrue(c.ready(5000));
        assertTrue(c.flag("new-checkout", false));
        // the flag the public key does not receive stays at the fallback
        assertFalse(c.flag("internal-limit", false));
        assertEquals("maybe", c.variant("internal-limit", "maybe"));
        assertEquals("true", c.variant("new-checkout", "x"));

        Map<String, Object> anon = net.flagRequests.get(0);
        assertEquals("production", anon.get("env"));
        assertEquals(c.visitor(), ((Map<String, Object>) anon.get("context")).get("id"));
        assertEquals("app", ((Map<String, Object>) anon.get("context")).get("device"));

        c.identify("u_4932", map("email", "ana@example.com", "company", "Shop X", "name", "Ana"));
        assertTrue(c.ready(5000));
        Map<String, Object> who = (Map<String, Object>) net.flagRequests.get(net.flagRequests.size() - 1).get("context");
        assertEquals(map("id", "u_4932", "email", "ana@example.com", "company", "Shop X", "device", "app"), who);
    }

    @Test
    void theSavedFlagsApplyOnTheNextLaunch() throws Exception {
        Client first = client();
        assertTrue(first.ready(5000));
        first.close(1000);

        net = new FakeTransport();
        net.offline = true;
        Client again = client();
        // offline, the last saved response answers right away
        assertTrue(again.ready(0));
        assertTrue(again.flag("new-checkout", false));
    }

    @Test
    void offlineReadyIsFalseAndTheFlagStaysAtTheFallback() {
        net.offline = true;
        Client c = client();
        assertFalse(c.ready(300));
        assertTrue(c.flag("x", true));
    }

    @Test
    void theExposureLeavesOncePerFlagAndUser() throws Exception {
        Client c = client();
        c.identify("u_4932", null);
        assertTrue(c.ready(5000));
        for (int i = 0; i < 3; i++) c.flag("new-checkout", false);
        assertTrue(c.flush(2000));
        List<Map<String, Object>> exposures = new ArrayList<>();
        for (Map<String, Object> e : net.items("/v1/events")) if ("exposure".equals(e.get("type"))) exposures.add(e);
        assertEquals(1, exposures.size());
        assertEquals("new-checkout", exposures.get(0).get("flag"));
        assertEquals("on", exposures.get(0).get("variant"));
        assertEquals("u_4932", exposures.get(0).get("person_id"));
    }

    // ----- the requests -----

    @Test
    void theLogCarriesTheUserTheVariantTheScreenAndTheRedaction() throws Exception {
        Client c = client();
        c.identify("u_4932", null);
        assertTrue(c.ready(5000));
        c.flag("new-checkout", false);
        c.screen("checkout");
        c.log("info", "charging order", map("order", 88231, "senha", "must-not-leak", "cpf", "529.982.247-25"));
        c.log("debug", "does not go: the minimum in production is info", null);
        assertTrue(c.flush(2000));
        List<Map<String, Object>> logs = net.items("/v1/logs");
        assertEquals(1, logs.size());
        Map<String, Object> log = logs.get(0);
        assertEquals("charging order", log.get("message"));
        assertEquals("u_4932", log.get("user_id"));
        assertEquals("on", log.get("flag.new-checkout"));
        assertEquals("/checkout", log.get("screen"));
        assertEquals("[redacted]", log.get("senha"));
        assertEquals("[redacted]", log.get("cpf"));
        assertEquals("com.shop.app", log.get("service"));
        assertEquals("2.14.1", log.get("release"));
        String raw = String.valueOf(net.to("/v1/logs").get(0).body);
        assertFalse(raw.contains("must-not-leak") || raw.contains("529.982.247-25"));
        Map<String, String> h = net.to("/v1/logs").get(0).headers;
        assertEquals("Bearer " + KEY, h.get("authorization"));
        assertEquals("fita-sh-android/" + Version.VALUE, h.get("user-agent"));
    }

    @Test
    void beforeSendCannotSendAPassword() throws Exception {
        Client c = client(new FitaOptions().key(KEY).host("http://127.0.0.1:9").beforeSend(item -> {
            ((Map<String, Object>) item.get("data")).put("token", "the-apps-secret");
            if ("discard".equals(((Map<String, Object>) item.get("data")).get("message"))) return null;
            return item;
        }));
        c.log("info", "stays", null);
        c.log("info", "discard", null);
        assertTrue(c.flush(2000));
        List<Map<String, Object>> logs = net.items("/v1/logs");
        assertEquals(1, logs.size());
        assertEquals("[redacted]", logs.get(0).get("token"));
    }

    @Test
    void theErrorGoesInTheSentryEnvelopeWithTheCauseFirst() throws Exception {
        Client c = client();
        c.identify("u_4932", null);
        RuntimeException e = new RuntimeException("gateway down", new IllegalStateException("database timeout"));
        String id = c.captureError(e, map("order", 88231));
        assertNotNull(id);
        assertTrue(c.flush(2000));
        Fakes.Sent sent = net.to("/api/1/envelope/").get(0);
        assertEquals("Sentry sentry_version=7, sentry_key=" + KEY + ", sentry_client=fita-sh-android/" + Version.VALUE,
                sent.headers.get("x-sentry-auth"));
        assertNull(sent.headers.get("authorization"));
        Map<String, Object> event = net.errors().get(0);
        assertEquals(id, event.get("event_id"));
        List<Map<String, Object>> values = (List<Map<String, Object>>) ((Map<String, Object>) event.get("exception")).get("values");
        assertEquals("database timeout", values.get(0).get("value"));
        assertEquals("gateway down", values.get(1).get("value"));
        assertEquals(map("type", "generic", "handled", true), values.get(1).get("mechanism"));
        assertEquals(map("id", "u_4932"), event.get("user"));
        assertEquals(map("order", 88231L), event.get("extra"));
        assertEquals("java", event.get("platform"));
        assertEquals("2.14.1", event.get("release"));
        // the stack has the file, the line and the function, and nothing else
        Map<String, Object> frame = ((List<Map<String, Object>>) ((Map<String, Object>) values.get(1).get("stacktrace")).get("frames")).get(0);
        for (String k : frame.keySet()) assertTrue(List.of("filename", "function", "module", "lineno", "in_app").contains(k), k);
    }

    @Test
    void theErrorCarriesTheMappingTxtIdTheGradlePluginPutInTheApp() throws Exception {
        device = new FakePlatform(new File(tmp, "fita"));
        // only digits, like a card: the id does not go through redaction, or through beforeSend
        device.symbolsId = "41111111-1111-3111-8111-111111111111";
        List<Object> seen = new ArrayList<>();
        Client c = client(new FitaOptions().key(KEY).host("http://127.0.0.1:9").beforeSend(item -> {
            seen.add(((Map<String, Object>) item.get("data")).get("debug_meta"));
            return item;
        }));
        c.captureError(new RuntimeException("handled"), null);
        c.anr(new ApplicationNotResponding(5000, null));
        c.uncaught(new RuntimeException("escaped"));
        assertTrue(c.flush(2000));
        List<Map<String, Object>> errors = net.errors();
        assertEquals(3, errors.size());
        for (Map<String, Object> e : errors) {
            assertEquals(map("images", List.of(map("type", "proguard", "uuid", device.symbolsId))), e.get("debug_meta"));
        }
        assertEquals(java.util.Arrays.asList(null, null, null), seen);
    }

    @Test
    void withoutThePluginOrWithAMalformedIdTheErrorGoesWithoutAnImage() throws Exception {
        for (String id : new String[] {null, "", "not an id", "41111111-1111-3111-8111-11111111111"}) {
            net = new FakeTransport();
            device = new FakePlatform(new File(tmp, "fita"));
            device.symbolsId = id;
            Client c = client();
            c.captureError(new RuntimeException("x"), null);
            assertTrue(c.flush(2000));
            assertFalse(net.errors().get(0).containsKey("debug_meta"), String.valueOf(id));
        }
    }

    @Test
    void theEventsBelongToTheDeviceWithTheVisitAndTheUser() throws Exception {
        Client c = client();
        c.screen("checkout");
        c.screen("checkout"); // rotating the device does not count twice
        c.identify("u_4932", map("email", "ana@example.com", "company", "Shop X"));
        c.track("purchased", map("revenue", 129.9, "order", 88231));
        c.appOpen(true, 812);
        assertTrue(c.flush(2000));
        List<Map<String, Object>> events = net.items("/v1/events");
        assertEquals(List.of("pageview", "identify", "event", "event"), types(events));
        for (Map<String, Object> e : events) {
            assertEquals("app", e.get("device"));
            assertEquals(c.visitor(), e.get("visitor_id"));
            assertEquals(c.session(), e.get("session_id"));
            assertEquals("/checkout", e.get("path"));
        }
        assertNull(events.get(0).get("person_id"));
        assertEquals("u_4932", events.get(1).get("person_id"));
        assertEquals(map("email", "ana@example.com", "company", "Shop X"), events.get(1).get("traits"));
        assertEquals(map("revenue", 129.9, "order", 88231L), events.get(2).get("properties"));
        assertEquals("app.open", events.get(3).get("name"));
        assertEquals(map("cold", true, "start_ms", 812L), events.get(3).get("properties"));
    }

    static List<Object> types(List<Map<String, Object>> events) {
        List<Object> out = new ArrayList<>();
        for (Map<String, Object> e : events) out.add(e.get("type"));
        return out;
    }

    @Test
    void theDeviceAndTheVisitLastFromOneLaunchToTheNext() throws Exception {
        Client first = client();
        String visitor = first.visitor();
        String session = first.session();
        first.close(0);
        Client again = client();
        assertEquals(visitor, again.visitor());
        assertEquals(session, again.session());
        assertTrue(visitor.matches("[a-z0-9]{22}"));
    }

    // ----- consent -----

    @Test
    void withoutConsentNoAnalyticsAndNothingAboutTheDeviceSaved() throws Exception {
        Client c = client(new FitaOptions().key(KEY).host("http://127.0.0.1:9").consent("pending"));
        assertTrue(c.ready(5000));
        c.screen("checkout");
        c.identify("u_4932", null);
        c.track("purchased", null);
        c.flag("new-checkout", false);
        c.log("info", "the log leaves", null);
        assertTrue(c.flush(2000));
        assertTrue(net.to("/v1/events").isEmpty());
        assertEquals(1, net.items("/v1/logs").size());
        assertFalse(new File(device.dir, "visitor").exists());
        assertFalse(new File(device.dir, "flags").exists());

        c.consent(true);
        assertTrue(new File(device.dir, "visitor").exists());
        c.track("purchased", null);
        assertTrue(c.flush(2000));
        assertEquals(List.of("pageview", "event"), types(net.items("/v1/events")));

        c.consent(false);
        assertFalse(new File(device.dir, "visitor").exists());
    }

    // ----- the queue on the device -----

    @Test
    void offlineTheQueueStaysOnTheDeviceAndLeavesOnTheNextLaunch() throws Exception {
        net.offline = true;
        Client first = client();
        first.log("info", "offline", null);
        first.captureError(new RuntimeException("saved"), null);
        assertFalse(first.flush(300));
        first.close(0);
        assertTrue(new File(device.dir, "logs").list().length > 0);
        assertTrue(new File(device.dir, "errors").list().length > 0);

        net.offline = false;
        Client again = client();
        assertTrue(again.flush(3000));
        assertEquals("offline", net.items("/v1/logs").get(0).get("message"));
        Map<String, Object> event = net.errors().get(0);
        assertEquals("saved", ((List<Map<String, Object>>) ((Map<String, Object>) event.get("exception")).get("values")).get(0).get("value"));
        assertEquals(0, new File(device.dir, "logs").list().length);
        assertEquals(0, new File(device.dir, "errors").list().length);
    }

    @Test
    void theErrorThatTakesTheAppDownStaysOnTheDeviceWithoutSpendingTheDeadlineOffline() throws Exception {
        net.offline = true;
        Client c = client();
        long t0 = System.nanoTime();
        c.uncaught(new IllegalStateException("unhandled crash"));
        long ms = (System.nanoTime() - t0) / 1_000_000;
        assertTrue(ms < 1500, "waited " + ms + " ms");
        String[] saved = new File(device.dir, "errors").list();
        assertEquals(1, saved.length);
        String body = new String(Files.readAllBytes(new File(new File(device.dir, "errors"), saved[0]).toPath()), StandardCharsets.UTF_8);
        assertTrue(body.contains("\"handled\":false") && body.contains("UncaughtExceptionHandler"), body);
    }

    @Test
    void theErrorThatTakesTheAppDownLeavesRightAwayWhenOnline() throws Exception {
        Client c = client();
        c.uncaught(new IllegalStateException("unhandled crash"));
        assertEquals(1, net.errors().size());
    }

    @Test
    void aRejectionIsNotRepeatedAndWarns() throws Exception {
        net.results.put("/v1/logs", new Transport.Result(false, false, -1, 403, "origin_not_allowed"));
        Client c = client();
        c.log("info", "one", null);
        c.flush(2000);
        assertEquals(1, net.to("/v1/logs").size());
        assertTrue(eventually(() -> device.printedText().contains("logs: rejected (origin_not_allowed)")));
        assertEquals(0, new File(device.dir, "logs").list().length);
    }

    @Test
    void theBatchOlderThan24hIsThrownAway() throws Exception {
        File dir = new File(new File(tmp, "fita"), "logs");
        assertTrue(dir.mkdirs());
        long old = System.currentTimeMillis() - 25L * 60 * 60 * 1000;
        Files.write(new File(dir, old + "-0000abcd-1-1.json").toPath(), "[{\"message\":\"old\"}]".getBytes(StandardCharsets.UTF_8));
        Files.write(new File(dir, "half.json.tmp").toPath(), "[".getBytes(StandardCharsets.UTF_8));
        Client c = client();
        c.log("info", "new", null);
        assertTrue(c.flush(2000));
        List<Map<String, Object>> logs = net.items("/v1/logs");
        assertEquals(1, logs.size());
        assertEquals("new", logs.get(0).get("message"));
        assertEquals(0, dir.list().length);
    }

    @Test
    void aFullQueueThrowsAwayDebugFirst() throws Exception {
        net.offline = true;
        Client c = client(new FitaOptions().key(KEY).host("http://127.0.0.1:9").logLevel("debug").bufferBytes(10 * 1024));
        StringBuilder big = new StringBuilder();
        for (int i = 0; i < 300; i++) big.append('x');
        for (int i = 0; i < 40; i++) {
            c.log("debug", "d" + i + big, null);
            c.flush(0);
        }
        c.log("error", "the error stays", null);
        c.flush(200);
        c.close(0);
        assertTrue(device.printedText().contains("the logs queue is full"), device.printedText());
        net.offline = false;
        Client again = client(new FitaOptions().key(KEY).host("http://127.0.0.1:9").logLevel("debug").bufferBytes(10 * 1024));
        assertTrue(again.flush(3000));
        List<Object> messages = new ArrayList<>();
        for (Map<String, Object> l : net.items("/v1/logs")) messages.add(l.get("message"));
        assertTrue(messages.contains("the error stays"), messages.toString());
        assertTrue(messages.size() < 41, "left " + messages.size());
    }

    // ----- never takes the app down -----

    @Test
    void afterCloseTheCallsDoNothing() throws Exception {
        Client c = client();
        assertTrue(c.close(5000));
        c.log("info", "after", null);
        c.track("after", null);
        assertNull(c.captureError(new RuntimeException("after"), null));
        assertTrue(c.flag("x", true));
        assertTrue(net.to("/v1/logs").isEmpty());
    }

    @Test
    void beforeInitTheCallsDoNothing() {
        Client c = new Client(new FakePlatform(tmp), net);
        c.log("info", "before", null);
        c.identify("u", null);
        c.screen("x");
        c.consent(true);
        c.uncaught(new RuntimeException("x"));
        assertFalse(c.flag("x", false));
        assertEquals("f", c.variant("x", "f"));
        assertFalse(c.flush(10));
        assertTrue(net.sent.isEmpty());
    }

    @Test
    void inDevelopmentItWritesToLogcatAndDoesNotSend() throws Exception {
        Client c = client(new FitaOptions().key(KEY).host("http://127.0.0.1:9").env("development"));
        c.log("debug", "only in logcat", map("senha", "x"));
        c.flush(500);
        assertTrue(net.to("/v1/logs").isEmpty());
        assertTrue(device.printedText().contains("(development, not sent) log"));
        assertFalse(device.printedText().contains("\"senha\":\"x\""));
    }

    @Test
    void theScreenNameComesFromTheActivity() {
        assertEquals("checkout", Hooks.screenName("CheckoutActivity"));
        // the path, the same in the mobile SDKs: the leading slash, and the name as the app wrote it
        assertEquals("/checkout", Scope.path(Hooks.screenName("CheckoutActivity")));
        assertEquals("/Checkout", Scope.path("Checkout"));
        assertEquals("/shop/checkout", Scope.path("/shop/checkout"));
        assertEquals("order-detail", Hooks.screenName("OrderDetailActivity"));
        assertEquals("main", Hooks.screenName("MainActivity"));
        assertEquals("order-detail", Hooks.screenName("OrderDetailFragment"));
        assertEquals("fragment", Hooks.screenName("Fragment"));
        assertEquals("pix-qr-code", Hooks.screenName("PixQRCodeActivity"));
        assertEquals("activity", Hooks.screenName("Activity"));
        assertEquals("checkout2", Hooks.screenName("Checkout2Activity"));
    }

    @Test
    void malformedOptionsStayAtTheDefaultAndWarn() throws Exception {
        Client c = client(new FitaOptions().key(KEY).host("http://127.0.0.1:9").logLevel("high").service("  ").env(" ").bufferBytes(-1)
                .redact(new RedactOptions().allow("senha", "cpf", null, "!")));
        String said = device.printedText();
        // version 2 of the rule (contract/redact.json): the app has the last word, and is warned
        assertTrue(said.contains("redact.allow lets senha through: the value goes to Fita in the clear"), said);
        assertTrue(said.contains("the log level high does not exist (debug, info, warn or error): using info"), said);
        assertTrue(said.contains("bufferBytes must be above 0"), said);
        c.log("debug", "does not go", null);
        c.log("info", "goes", map("cpf", "529.982.247-25", "senha", "released", "password", "must-not-leak"));
        c.log("fatal", "this level does not exist", null);
        assertTrue(c.flush(2000));
        List<Map<String, Object>> logs = net.items("/v1/logs");
        assertEquals(1, logs.size());
        assertEquals("com.shop.app", logs.get(0).get("service"));
        assertEquals("production", logs.get(0).get("env"));
        assertEquals("released", logs.get(0).get("senha"));
        assertEquals("[redacted]", logs.get(0).get("password"));
    }

    @Test
    void aHugeQueueCapDoesNotOverflowTheMath() throws Exception {
        net.offline = true;
        Client c = client(new FitaOptions().key(KEY).host("http://127.0.0.1:9").bufferBytes(Long.MAX_VALUE / 2));
        for (int i = 0; i < 5; i++) {
            c.log("info", "saved " + i, null);
            c.background();
        }
        net.offline = false;
        assertTrue(c.flush(3000));
        assertEquals(5, net.items("/v1/logs").size(), "none was thrown away");
    }

    @Test
    void aRejectionSaysWhatToCheck() throws Exception {
        Object[][] cases = {
            {new Transport.Result(false, false, -1, 401, "invalid_key"), "logs: the key was rejected"},
            {new Transport.Result(false, false, -1, 307, "redirect"), "logs: the host answered with a redirect (307)"},
            {new Transport.Result(false, false, -1, 422, "invalid_body"), "logs: rejected (422 invalid_body)"},
        };
        Client c = client();
        for (Object[] k : cases) {
            net.results.put("/v1/logs", (Transport.Result) k[0]);
            c.log("info", "x", null);
            c.flush(2000);
            assertTrue(device.printedText().contains((String) k[1]), device.printedText());
        }
    }

    @Test
    void aBeforeSendThatReturnsSomethingElseDoesNotSend() throws Exception {
        Object[] answers = {null, map(), map("data", "not a map")};
        int[] n = new int[1];
        Client c = client(new FitaOptions().key(KEY).host("http://127.0.0.1:9").beforeSend(item -> (Map<String, Object>) answers[n[0]++]));
        for (int i = 0; i < answers.length; i++) c.log("info", "x", null);
        assertEquals(3, n[0]);
        assertTrue(c.flush(2000));
        assertTrue(net.sent.isEmpty());
    }

    // ----- the native crash (fita-android-ndk) -----

    static final class Scopes implements FitaBridge.ScopeListener {
        final List<Map<String, Object>> seen = new ArrayList<>();
        boolean closed;

        @Override
        public void changed(byte[] json) {
            try {
                seen.add((Map<String, Object>) Json.parse(json, 1 << 20, 16));
            } catch (Json.ParseException e) {
                throw new AssertionError(e);
            }
        }

        @Override
        public void closed() {
            closed = true;
        }

        Map<String, Object> last() {
            return seen.get(seen.size() - 1);
        }
    }

    @Test
    void theCrashScopeFollowsTheUserTheVariantAndTheScreen() throws Exception {
        Client c = client();
        assertTrue(c.ready(5000));
        Scopes s = new Scopes();
        assertTrue(c.onScope(s));
        assertEquals(1, s.seen.size(), "the current one, right away");
        assertEquals("production", s.last().get("env"));
        assertEquals("2.14.1", s.last().get("release"));
        assertEquals(map("service", "com.shop.app"), s.last().get("tags"));
        assertFalse(s.last().containsKey("user"));
        c.identify("u_4932", map("email", "ana@example.com"));
        assertEquals(map("id", "u_4932"), s.last().get("user"), "without the email: it is saved on the device");
        c.screen("checkout");
        assertTrue(c.ready(5000));
        assertTrue(c.flag("new-checkout", false));
        assertEquals(map("service", "com.shop.app", "flag.new-checkout", "on", "screen", "/checkout"), s.last().get("tags"));
        int n = s.seen.size();
        c.flag("new-checkout", false);
        c.screen("checkout");
        assertEquals(n, s.seen.size(), "without a change, nothing");
        c.close(1000);
        assertTrue(s.closed);
        assertFalse(c.onScope(s), "turned off");
    }

    @Test
    void theNativeCrashLeavesWithTheScopeFromWhenTheAppDied() throws Exception {
        Client c = client(new FitaOptions().key(KEY).host("http://127.0.0.1:9").release("3.0.0"));
        List<Map<String, Object>> images = List.of(map("type", "elf", "code_id", "4111111111111111", "image_addr", "0x1000"));
        String scope = "{\"env\":\"staging\",\"release\":\"2.14.0\",\"tags\":{\"flag.new-checkout\":\"on\"},"
                + "\"user\":{\"id\":\"u_4932\"},\"contexts\":{\"os\":{\"name\":\"Android\"}}}";
        String id = "0123456789abcdef0123456789abcdef";
        assertTrue(c.sendCrash(id, map("type", "SIGSEGV", "value", "x"), images, 1797000000.5, map("senha", "must-not-leak"), scope));
        // the cut record, without the scope: the current one applies
        assertTrue(c.sendCrash(id.replace('0', '1'), map("type", "SIGABRT"), List.of(), 0, map(), "{\"env\""));
        assertTrue(c.flush(3000));
        // each error is a request, and they leave together: the order of arrival is not a promise
        boolean inOrder = id.equals(net.errors().get(0).get("event_id"));
        Map<String, Object> e = net.errors().get(inOrder ? 0 : 1);
        assertEquals(id, e.get("event_id"));
        assertEquals("native", e.get("platform"));
        assertEquals("fatal", e.get("level"));
        assertEquals("staging", e.get("environment"));
        assertEquals("2.14.0", e.get("release"));
        assertEquals(1797000000.5, e.get("timestamp"));
        assertEquals(map("id", "u_4932"), e.get("user"));
        assertEquals(map("flag.new-checkout", "on"), e.get("tags"));
        assertEquals(map("images", images), e.get("debug_meta"));
        assertEquals(map("senha", "[redacted]"), e.get("extra"));
        Map<String, Object> cut = net.errors().get(inOrder ? 1 : 0);
        assertEquals("3.0.0", cut.get("release"));
        assertEquals("production", cut.get("environment"));
        assertTrue(((Number) cut.get("timestamp")).doubleValue() > 1_700_000_000.0);
        c.close(1000);
        assertFalse(c.sendCrash(id, map(), List.of(), 0, map(), ""), "turned off, the record stays for the next launch");
    }

    // ----- FitaBridge mode (Flutter, React Native) -----

    @Test
    void inBridgeModeOnlyTheErrorLeavesWithTheOuterUserAndVariants() throws Exception {
        FitaOptions o = new FitaOptions().key(KEY).host("http://127.0.0.1:9");
        o.hybrid = true;
        Client c = client(o);
        assertTrue(c.isActive());
        c.appOpen(true, 120);
        c.track("purchased", map("revenue", 1));
        c.identify("u_9", null);
        assertFalse(c.flag("new-checkout", false), "flags belong to the outer SDK");
        c.scope("u_4932", Map.of("new-checkout", "on"), "/checkout");
        c.uncaught(new IllegalStateException("broke in native code"));
        assertTrue(c.flush(2000));
        assertTrue(net.flagRequests.isEmpty(), "does not fetch flags");
        assertTrue(net.to("/v1/events").isEmpty(), "sends no events");
        assertFalse(new File(device.dir, "visitor").exists(), "saves no device id");
        Map<String, Object> event = net.errors().get(0);
        assertEquals(map("id", "u_4932"), event.get("user"));
        Map<String, Object> tags = (Map<String, Object>) event.get("tags");
        assertEquals("on", tags.get("flag.new-checkout"));
        assertEquals("/checkout", tags.get("screen"));
        c.consent(true);
        c.track("purchased", null);
        assertTrue(c.flush(2000));
        assertTrue(net.to("/v1/events").isEmpty(), "consent does not turn Analytics on in bridge mode");
    }
}
