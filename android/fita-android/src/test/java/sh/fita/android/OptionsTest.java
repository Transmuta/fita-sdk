package sh.fita.android;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static sh.fita.android.ClientTest.KEY;
import static sh.fita.android.ClientTest.map;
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

/** The batch, the burst cap, what is kept of the user, and what the app is told about a wrong option. */
@SuppressWarnings("unchecked")
class OptionsTest {
    @TempDir File tmp;
    final Fakes.FakeTransport net = new Fakes.FakeTransport();
    final List<Client> clients = new ArrayList<>();
    Fakes.FakePlatform device;

    Client start(FitaOptions options) {
        device = new Fakes.FakePlatform(new File(tmp, "fita"));
        Client c = new Client(device, net);
        clients.add(c);
        c.init(options.key(KEY).host("http://127.0.0.1:9"));
        return c;
    }

    @AfterEach
    void close() {
        for (Client c : clients) c.close(0);
        Fita.swap(null);
    }

    // ----- the batch -----

    @Test
    void aRequestIsNeverMoreThanFitaTakesWithThePublicKey() throws Exception {
        Client c = start(new FitaOptions());
        String text = "x".repeat(2000);
        for (int i = 0; i < 250; i++) c.log("info", "n" + i, null);
        for (int i = 0; i < 100; i++) c.log("info", text, null);
        for (int i = 0; i < 150; i++) c.track("tap", null);
        assertTrue(c.flush(10_000));
        for (Fakes.Sent s : net.sent) {
            assertTrue(((List<?>) s.json()).size() <= 100, "items");
            assertTrue(s.body.length() <= 64 * 1024, "bytes: " + s.body.length());
        }
        assertEquals(350, net.items("/v1/logs").size());
        assertEquals(150, net.items("/v1/events").size());
    }

    @Test
    void theAppChoosesTheBatchWithinTheLimits() throws Exception {
        Client c = start(new FitaOptions().batch(new BatchOptions().intervalMillis(60_000).maxItems(3)));
        assertFalse(device.printedText().contains("batch"), device.printedText());
        c.log("info", "1", null);
        c.log("info", "2", null);
        Thread.sleep(1300);
        assertEquals(0, net.items("/v1/logs").size());
        c.log("info", "3", null);
        assertTrue(eventually(() -> net.to("/v1/logs").size() == 1));

        start(new FitaOptions().batch(new BatchOptions().intervalMillis(1).maxItems(5000).maxBytes(Long.MAX_VALUE)));
        String said = device.printedText();
        assertTrue(said.contains("batch.intervalMillis goes from 100 to 60000: using 100."), said);
        assertTrue(said.contains("batch.maxItems goes from 1 to 100: using 100."), said);
        assertTrue(said.contains("batch.maxBytes goes from 1024 to 61440: using 61440."), said);
    }

    @Test
    void whatPassesTheSizeFitaTakesIsCutAndNotLost() throws Exception {
        Client c = start(new FitaOptions());
        Exception deep = new RuntimeException("root " + "r".repeat(3000));
        for (int i = 0; i < 5; i++) deep = new RuntimeException("level " + i, deep);
        c.log("error", "payment failed", map("error", deep, "order", 7));
        assertTrue(device.printedText().contains("8 KB"), device.printedText());
        Map<String, Object> many = new LinkedHashMap<>();
        for (int i = 0; i < 190; i++) many.put("field_" + i, "é".repeat(150));
        c.log("info", "m".repeat(30_000), many);
        c.track("purchased", map("revenue", 129.9, "note", "n".repeat(30_000)));
        c.track("tap", many);
        assertTrue(c.flush(5000));
        for (String path : new String[] {"/v1/logs", "/v1/events"}) {
            for (Map<String, Object> item : net.items(path)) assertTrue(Json.writeBytes(item).length <= 8192, item.toString());
        }
        List<Map<String, Object>> logs = net.items("/v1/logs");
        assertEquals("payment failed", logs.get(0).get("message"));
        assertEquals(7L, logs.get(0).get("order"));
        Map<String, Object> error = (Map<String, Object>) logs.get(0).get("error");
        assertEquals("level 4", error.get("message"));
        assertTrue(error.get("stack").toString().contains("OptionsTest"), "the top of the stack stays");
        assertTrue(logs.get(1).get("message").toString().startsWith("mmm"));
        assertEquals("com.shop.app", logs.get(1).get("service"));
        List<Map<String, Object>> events = net.items("/v1/events");
        assertEquals(129.9, ((Map<String, Object>) events.get(0).get("properties")).get("revenue"));
        assertEquals("tap", events.get(1).get("name"));
        assertTrue(events.get(1).containsKey("visitor_id"));
    }

    // ----- the burst cap -----

    @Test
    void aBurstOfLogsIsCappedAndSaysHowManyItDropped() throws Exception {
        Client c = start(new FitaOptions().burst(5, 60_000));
        for (int i = 0; i < 20; i++) c.log("info", "loop", null);
        c.log("error", "the one that matters", null);
        assertTrue(c.flush(5000));
        List<Map<String, Object>> logs = net.items("/v1/logs");
        assertEquals(7, logs.size());
        Map<String, Object> said = logs.get(6);
        assertEquals("fita: 15 logs dropped by the burst cap", said.get("message"));
        assertEquals("warn", said.get("level"));
        assertEquals(15L, said.get("fita.dropped"));
        assertEquals("com.shop.app", said.get("service"));
        assertTrue(device.printedText().contains("15 logs dropped by the burst cap"), device.printedText());
        // in the background, what was not said yet goes too: the app may not come back
        c.log("info", "loop", null);
        c.background();
        assertTrue(eventually(() -> net.to("/v1/logs").toString().length() > 0 && dropped() == 2));
    }

    private int dropped() {
        try {
            int n = 0;
            for (Map<String, Object> log : net.items("/v1/logs")) if (log.containsKey("fita.dropped")) n++;
            return n;
        } catch (Exception e) {
            return -1;
        }
    }

    @Test
    void theBurstCapCanBeTurnedOffAndAWrongOneIsTheDefault() throws Exception {
        Client c = start(new FitaOptions().burst(1, 60_000).burst(false));
        for (int i = 0; i < 50; i++) c.log("info", "loop", null);
        assertTrue(c.flush(5000));
        assertEquals(50, net.items("/v1/logs").size());
        start(new FitaOptions().burst(-1, 0));
        assertTrue(device.printedText().contains("using 10000 logs per 5000 ms"), device.printedText());
        c = start(new FitaOptions().burst(2, Long.MAX_VALUE).burst(true));
        for (int i = 0; i < 50; i++) c.log("info", "loop", null);
        assertTrue(c.flush(5000));
        assertEquals(100, net.items("/v1/logs").size());
    }

    // ----- the user -----

    @Test
    void aPropertyDecidesTheFlagsAndOnlyTheNamedOnesAreKept() throws Exception {
        Client c = start(new FitaOptions().keepProperties("plan", " ", null));
        assertTrue(c.ready(5000));
        c.identify("u1", map("email", "ana@example.com", "company", 7, "properties",
                map("plan", "pro", "phone", "+55 11 99999-0000", "seats", 3, "tags", List.of("a"))));
        assertTrue(c.ready(5000));
        Map<String, Object> asked = net.flagRequests.get(net.flagRequests.size() - 1);
        assertEquals(map("id", "u1", "email", "ana@example.com", "properties", map("plan", "pro", "phone", "+55 11 99999-0000", "seats", 3L),
                "device", "app"), asked.get("context"));
        assertTrue(c.flush(5000));
        Map<String, Object> event = net.items("/v1/events").get(0);
        assertEquals(map("email", "ana@example.com", "properties", map("plan", "pro")), event.get("traits"));
    }

    @Test
    void theSameUserWithAnotherPlanAsksForTheFlagsAgain() throws Exception {
        Client c = start(new FitaOptions());
        assertTrue(c.ready(5000));
        c.identify("u1", map("properties", map("plan", "free")));
        assertTrue(c.ready(5000));
        int before = net.flagRequests.size();
        c.identify("u1", map("properties", map("plan", "free")));
        Thread.sleep(200);
        assertEquals(before, net.flagRequests.size(), "nothing changed");
        net.flagsBody = "{\"flags\":{\"new-checkout\":{\"variant\":\"off\",\"value\":\"\"}}}";
        net.flagsDelayMs = 200;
        c.identify("u1", map("properties", map("plan", "pro")));
        // until the answer, the ones of a moment ago; and ready waits for the new ones, not for those saved
        assertTrue(c.flag("new-checkout", false));
        assertTrue(c.ready(5000));
        assertFalse(c.flag("new-checkout", true));
        // the user saw both variants, and counts in both
        assertTrue(c.flush(5000));
        List<Object> seen = new ArrayList<>();
        for (Map<String, Object> e : net.items("/v1/events")) if ("exposure".equals(e.get("type"))) seen.add(e.get("variant"));
        assertEquals(List.of("on", "off"), seen);
    }

    @Test
    void theFlagsSavedForAnotherPlanDoNotAnswerOnTheNextLaunch() throws Exception {
        Client first = start(new FitaOptions());
        assertTrue(first.ready(5000));
        first.identify("u1", map("email", "ana@example.com", "properties", map("plan", "pro")));
        assertTrue(first.ready(5000));
        first.close(1000);
        String saved = new String(Files.readAllBytes(new File(tmp, "fita/flags").toPath()), StandardCharsets.UTF_8);
        assertFalse(saved.contains("ana@example.com"), "the traits are not written on the device: " + saved);

        net.offline = true;
        Client same = start(new FitaOptions());
        same.identify("u1", map("email", "ana@example.com", "properties", map("plan", "pro")));
        assertTrue(same.ready(0), "the same user, as they were: the saved ones apply");
        assertTrue(same.flag("new-checkout", false));
        same.close(0);
        Client changed = start(new FitaOptions());
        changed.identify("u1", map("email", "ana@example.com", "properties", map("plan", "free")));
        assertFalse(changed.ready(100));
    }

    @Test
    void nobodyIsNotAUser() throws Exception {
        Client c = start(new FitaOptions());
        for (String id : new String[] {null, "", "  ", "null", "undefined", "NaN"}) c.identify(id, map("email", "x@example.com"));
        c.track("tap", null);
        assertTrue(c.flush(5000));
        List<Map<String, Object>> events = net.items("/v1/events");
        assertEquals(1, events.size());
        assertFalse(events.get(0).containsKey("person_id"));
    }

    // ----- the warnings -----

    @Test
    void aWrongConsentAndAMissingReleaseAreSaid() throws Exception {
        device = new Fakes.FakePlatform(new File(tmp, "other")) {
            @Override
            public String appVersion() {
                return null;
            }
        };
        for (String env : new String[] {"production", "development"}) {
            device.printed.clear();
            Client c = new Client(device, net);
            clients.add(c);
            c.init(new FitaOptions().key(KEY).host("http://127.0.0.1:9").env(env).consent("yes"));
            assertTrue(device.printedText().contains("consent yes does not exist (granted or pending): using granted"), device.printedText());
            assertEquals(env.equals("production"), device.printedText().contains("no release"), device.printedText());
        }
        Client held = start(new FitaOptions().consent(" Pending "));
        assertFalse(device.printedText().contains("consent"), device.printedText());
        held.track("tap", null);
        assertTrue(held.flush(5000));
        assertTrue(net.items("/v1/events").isEmpty());
    }

    @Test
    void lookingForTheFolderIsAllowedToTouchTheDisk() {
        // an app with StrictMode and penaltyDeath would close on init
        boolean[] allowed = new boolean[1];
        List<Boolean> asked = new ArrayList<>();
        device = new Fakes.FakePlatform(new File(tmp, "fita")) {
            @Override
            public File dir() {
                asked.add(allowed[0]);
                return super.dir();
            }

            @Override
            public Object allowDisk() {
                allowed[0] = true;
                return null;
            }

            @Override
            public void restoreDisk(Object token) {
                allowed[0] = false;
            }
        };
        Client c = new Client(device, net);
        clients.add(c);
        c.init(new FitaOptions().key(KEY).host("http://127.0.0.1:9"));
        assertEquals(List.of(true), asked);
        assertFalse(allowed[0]);
    }

    // ----- the static calls -----

    @Test
    void aCallBeforeInitIsSaidAndNothingElseHappens() {
        Fita.early = false;
        assertTrue(Fita.flag("new-checkout", true));
        assertTrue(Fita.early);
        Fita.info("early");
        assertEquals("x", Fita.variant("layout", "x"));
        assertTrue(Fita.close());
    }

    @Test
    void anErrorInPlaceOfTheFieldsAndAUserByNumber() throws Exception {
        Client c = start(new FitaOptions().logLevel("debug"));
        Fita.swap(c);
        Exception error = new IllegalStateException("gateway down");
        Fita.identify(4932);
        Fita.debug("d", error);
        Fita.info("i", error);
        Fita.warn("w", error);
        Fita.error("e", error);
        Fita.error("alone", (Throwable) null);
        assertTrue(c.flush(5000));
        List<Map<String, Object>> logs = net.items("/v1/logs");
        assertEquals(5, logs.size());
        for (int i = 0; i < 4; i++) {
            assertEquals("gateway down", ((Map<String, Object>) logs.get(i).get("error")).get("message"));
            assertEquals("4932", logs.get(i).get("user_id"));
        }
        assertFalse(logs.get(4).containsKey("error"));
    }
}
