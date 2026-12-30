package sh.fita.android.replay;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

@SuppressWarnings("unchecked")
class RecorderTest {
    private static final long T = 1798459200000L;
    private static final String A = "data:image/webp;base64,AAAA";
    private static final String B = "data:image/webp;base64,BBBB";

    private final FakeLink link = new FakeLink();
    private final List<Long> alarms = new ArrayList<>();
    private final Recorder recorder = new Recorder(link, alarms::add, Wanted.patterns(Arrays.asList("/pin", "/account/*")));

    private static Map<String, Object> wanted(double sample, double onError) {
        return Events.map("enabled", true, "sample_rate", sample, "on_error", onError);
    }

    private void begin(double sample, double onError) {
        recorder.visit("device0001", "visit0001", T, wanted(sample, onError), 0.5);
    }

    private List<String> paths() {
        List<String> out = new ArrayList<>();
        for (Map<String, Object> c : link.sent) out.add(c.get("seq") + " " + c.get("view") + " " + c.get("path"));
        return out;
    }

    @Test
    void contractSettings() throws Exception {
        Map<String, Object> settings = (Map<String, Object>) sh.fita.android.Recorder.contract("device_replay.json").get("settings");
        int cases = 0;
        for (Map<String, Object> c : (List<Map<String, Object>>) settings.get("cases")) {
            if (!((Map<String, Object>) c.get("code")).isEmpty()) continue; // off in the code: FitaReplay does not even begin
            cases++;
            FakeLink to = new FakeLink();
            Recorder r = new Recorder(to, ms -> {}, Collections.emptyList());
            Map<String, Object> replay = c.get("replay") == null ? Collections.emptyMap() : (Map<String, Object>) c.get("replay");
            Map<String, Object> expected = (Map<String, Object>) c.get("expected");
            boolean consent = (Boolean) c.get("consent");
            r.visit(consent ? "device0001" : null, "visit0001", T, replay, 0);
            r.screen("/home", T);
            assertEquals(expected != null, r.isOn(T), (String) c.get("name"));
            if (expected == null) {
                r.frame(A, 360, 780, T);
                r.error("e", "", T);
                assertTrue(to.sent.isEmpty() && r.waiting().isEmpty(), (String) c.get("name"));
            } else {
                Wanted w = Wanted.read(replay);
                assertEquals(((Number) expected.get("sample_rate")).doubleValue(), w.sampleRate);
                assertEquals(((Number) expected.get("on_error")).doubleValue(), w.onError);
            }
        }
        assertEquals(5, cases);
    }

    @Test
    void contractScreens() throws Exception {
        Map<String, Object> screens = (Map<String, Object>) sh.fita.android.Recorder.contract("device_replay.json").get("screens");
        for (Map<String, Object> c : (List<Map<String, Object>>) screens.get("cases")) {
            Map<String, Object> replay = wanted(1, 0);
            replay.put("screens", c.get("screens"));
            replay.put("ignore_screens", c.get("ignore_screens"));
            assertEquals(c.get("recorded"), Wanted.read(replay).has((String) c.get("screen")), c.toString());
        }
    }

    /** The first two examples of the contract, byte by byte: only the picture is not in them. */
    @Test
    void contractChunks() throws Exception {
        Map<String, Object> chunks = (Map<String, Object>) sh.fita.android.Recorder.contract("device_replay.json").get("chunks");
        List<Map<String, Object>> examples = (List<Map<String, Object>>) chunks.get("examples");
        begin(1, 0);
        recorder.screen("/order/:id", T);
        recorder.frame("{{webp_a}}", 360, 780, T);
        recorder.frame("{{webp_b}}", 360, 780, T + 1000);
        recorder.touch(180, 390, 360, 780, T + 1500);
        recorder.frame("{{webp_a}}", 360, 780, T + 11_000);
        recorder.error("IllegalStateException: cart is empty", "CartViewModel.kt:42", T + 12_500);
        assertEquals(2, link.sent.size());
        for (int i = 0; i < 2; i++) {
            assertEquals(sh.fita.android.Recorder.json(examples.get(i).get("body")), sh.fita.android.Recorder.json(link.sent.get(i)));
        }
    }

    @Test
    void contractEvents() throws Exception {
        Map<String, Object> events = (Map<String, Object>) sh.fita.android.Recorder.contract("device_replay.json").get("events");
        Map<String, Object> mine = Events.map(
                "size", Events.size(T, 360, 780),
                "snapshot", Events.snapshot(T + 1, "{{webp_a}}"),
                "frame", Events.frame(T + 1000, "{{webp_b}}"),
                "screen", Events.screen(T + 2, "/order/:id"),
                "touch", Events.touch(T + 1500, 180, 390, 360, 780, 1),
                "repeated_touch", Events.touch(T + 1900, 180, 390, 360, 780, 4),
                "error", Events.error(T + 2500, "IllegalStateException: cart is empty", "CartViewModel.kt:42"));
        assertEquals(events.keySet(), mine.keySet());
        for (String name : events.keySet()) assertEquals(sh.fita.android.Recorder.json(events.get(name)), sh.fita.android.Recorder.json(mine.get(name)), name);
    }

    @Test
    void eachScreenIsAViewWithItsOwnPage() {
        begin(1, 0);
        recorder.screen("/home", T);
        recorder.frame(A, 360, 780, T);
        recorder.screen("/home", T + 100); // the same one
        recorder.screen("/cart", T + 2000);
        recorder.frame(A, 360, 780, T + 2100);
        recorder.close();
        assertEquals(Arrays.asList("0 0 /home", "1 1 /cart"), paths());
        for (Map<String, Object> c : link.sent) assertEquals(Arrays.asList("size", "page", "nav"), FakeLink.kinds(c));
    }

    @Test
    void theScreenAndTheTouchesMayComeBeforeThePicture() {
        recorder.screen("/home", T);
        begin(1, 0);
        recorder.touch(10, 10, 360, 780, T + 50);
        for (int i = 0; i < 40; i++) recorder.touch(200, i * 100, 360, 780, T + 60);
        recorder.frame(A, 360, 780, T + 100);
        recorder.close();
        List<Map<String, Object>> events = FakeLink.events(link.sent.get(0));
        assertEquals(3 + 20, events.size());
        long last = 0;
        for (Map<String, Object> e : events) {
            assertTrue((Long) e.get("timestamp") >= last);
            last = (Long) e.get("timestamp");
        }
    }

    @Test
    void aChunkClosesByTimeBySizeAndByHowManyPictures() {
        begin(1, 0);
        recorder.screen("/home", T);
        recorder.frame(A, 360, 780, T);
        assertEquals(Collections.singletonList(Recorder.CHUNK_MS), alarms);
        recorder.tick(T + 4000);
        assertEquals(Arrays.asList(Recorder.CHUNK_MS, 6000L), alarms);
        assertTrue(link.sent.isEmpty());
        recorder.tick(T + 10_000);
        assertEquals(1, link.sent.size());
        recorder.tick(T + 20_000); // nothing open: a screen that stands still makes no chunk
        assertEquals(1, link.sent.size());
        recorder.frame(String.join("", Collections.nCopies(180_000, "A")), 360, 780, T + 21_000);
        assertEquals(2, link.sent.size());
        for (int i = 0; i < 60; i++) recorder.frame(A, 360, 780, T + 22_000 + i);
        assertEquals(3, link.sent.size());
        assertEquals(60, FakeLink.events(link.sent.get(2)).size());
    }

    @Test
    void aTurnedDeviceHasANewPageInANewChunk() {
        begin(1, 0);
        recorder.screen("/home", T);
        recorder.frame(A, 360, 780, T);
        recorder.frame(B, 780, 360, T + 1000);
        recorder.close();
        assertEquals(Arrays.asList("size", "page"), FakeLink.kinds(link.sent.get(1)));
        assertEquals(0, link.sent.get(1).get("view"));
    }

    @Test
    void theThirdTouchInTheSamePlaceWithinASecondIsRage() {
        begin(1, 0);
        recorder.screen("/home", T);
        recorder.frame(A, 360, 780, T);
        recorder.touch(100, 100, 360, 780, T + 100);
        recorder.touch(110, 110, 360, 780, T + 300);
        recorder.touch(300, 700, 360, 780, T + 400); // elsewhere
        recorder.touch(100, 105, 360, 780, T + 500);
        recorder.touch(100, 100, 360, 780, T + 3000);
        recorder.touch(100, 100, 360, 780, T + 3900);
        recorder.touch(100, 100, 360, 780, T + 4800); // never three within a second
        recorder.close();
        assertEquals(Arrays.asList("size", "page", "nav", "click", "click", "click", "rage", "click", "click", "click"), FakeLink.kinds(link.sent.get(0)));
    }

    /** Neither the picture nor the touch of a screen that is not recorded, nor what was near it, may go. */
    @Test
    void aScreenNeverRecordedLeavesNothingAndCountsAsAView() {
        begin(1, 1);
        recorder.screen("/home", T);
        recorder.frame(A, 360, 780, T);
        recorder.frame(B, 360, 780, T + 5000);
        recorder.touch(1, 1, 360, 780, T + 5100);
        recorder.screen("/pin", T + 5500); // the last picture may already be of it
        assertEquals(Arrays.asList("size", "page", "nav"), FakeLink.kinds(link.sent.get(0)));
        assertFalse(recorder.isOn(T + 6000));
        recorder.frame(B, 360, 780, T + 6000);
        recorder.touch(5, 5, 360, 780, T + 6000);
        recorder.error("e", "", T + 6100);
        recorder.screen("/account/card", T + 7000);
        recorder.screen("/done", T + 9000);
        assertFalse(recorder.isOn(T + 9500)); // still near the other one
        recorder.frame(B, 360, 780, T + 9500);
        recorder.frame(B, 360, 780, T + 10_100);
        recorder.close();
        assertEquals(Arrays.asList("0 0 /home", "1 3 /done"), paths());
    }

    @Test
    void aScreenThatOnlyFlashedBeforeOneNeverRecordedLeavesNothing() {
        begin(1, 0);
        recorder.screen("/home", T);
        recorder.frame(A, 360, 780, T);
        recorder.screen("/pin", T + 300);
        assertTrue(link.sent.isEmpty());
    }

    /** Not drawn, it keeps the last minute and nothing leaves until an error. */
    @Test
    void theLastMinuteWaitsForAnError() {
        begin(0, 1);
        recorder.screen("/home", T);
        for (int i = 0; i < 120; i++) recorder.frame(i % 2 == 0 ? A : B, 360, 780, T + i * 1000L);
        assertTrue(link.sent.isEmpty());
        assertTrue(recorder.waiting().size() <= 8);
        recorder.error("boom", "Cart.kt:7", T + 120_500);
        assertTrue(link.sent.size() >= 6);
        long first = (Long) FakeLink.events(link.sent.get(0)).get(0).get("timestamp");
        assertTrue(first >= T + 50_000, "nothing older than the minute");
        assertEquals(Arrays.asList("size", "page", "nav"), FakeLink.kinds(link.sent.get(0)).subList(0, 3));
        List<String> last = FakeLink.kinds(link.sent.get(link.sent.size() - 1));
        assertEquals("error", last.get(last.size() - 1));
        for (int i = 0; i < link.sent.size(); i++) assertEquals(i, link.sent.get(i).get("seq"));
        int before = link.sent.size();
        recorder.frame(A, 360, 780, T + 121_000); // from here on it goes as it happens
        recorder.close();
        assertEquals(before + 1, link.sent.size());
    }

    @Test
    void theOneThatWaitsAlsoHasALimitOfMemory() {
        begin(0, 1);
        recorder.screen("/home", T);
        String big = String.join("", Collections.nCopies(180_000, "A"));
        for (int i = 0; i < 30; i++) recorder.frame(big, 360, 780, T + i * 1000L);
        assertTrue(recorder.waiting().size() <= 4, "" + recorder.waiting().size());
    }

    @Test
    void theDrawIsOncePerVisitAndAlsoHoldsAfterTheAppReopens() {
        recorder.visit("device0001", "visit0001", T, wanted(0.4, 0), 0.5);
        recorder.screen("/home", T);
        assertFalse(recorder.isOn(T));
        recorder.visit("device0001", "visit0001", T, wanted(1, 1), 0); // the change is for the next visit
        assertFalse(recorder.isOn(T));
        recorder.visit("device0001", "visit0002", T, wanted(1, 1), 0);
        assertTrue(recorder.isOn(T));
        recorder.frame(A, 360, 780, T);
        recorder.close();

        Recorder again = new Recorder(link, ms -> {}, Collections.emptyList());
        again.visit("device0001", "visit0002", T, wanted(0.1, 0), 0.99);
        again.screen("/cart", T + 60_000);
        assertTrue(again.isOn(T + 60_000));
        again.frame(A, 360, 780, T + 60_000);
        again.close();
        assertEquals(Arrays.asList("0 0 /home", "1 1 /cart"), paths());
    }

    @Test
    void onErrorIsDrawnAmongTheOnesThatWereNot() {
        recorder.visit("device0001", "visit0001", T, wanted(0.5, 0.5), 0.8); // 0.6 of the other half
        assertFalse(recorder.isOn(T));
        recorder.screen("/home", T);
        assertFalse(recorder.isOn(T));
        recorder.visit("device0001", "visit0002", T, wanted(0.5, 0.5), 0.7); // 0.4 of it
        assertTrue(recorder.isOn(T));
    }

    @Test
    void withoutConsentNothingStays() {
        begin(0, 1);
        recorder.screen("/home", T);
        recorder.frame(A, 360, 780, T);
        recorder.close();
        assertEquals(1, recorder.waiting().size());
        recorder.visit(null, "", 0, Collections.emptyMap(), 0);
        assertTrue(recorder.waiting().isEmpty());
        recorder.error("e", "", T + 1);
        recorder.close();
        assertTrue(link.sent.isEmpty());
        assertFalse(recorder.isOn(T));
    }

    @Test
    void itStopsAtAnHourAtTooManyChunksAndWhenToldTo() {
        begin(1, 0);
        recorder.screen("/home", T);
        for (int i = 0; i < 50; i++) {
            recorder.frame(A, 360, 780, T + i * 100);
            recorder.close();
        }
        assertEquals(28, link.sent.size()); // in one minute
        recorder.frame(B, 360, 780, T + 70_000);
        recorder.close();
        assertEquals(Arrays.asList("size", "page", "nav"), FakeLink.kinds(link.sent.get(28))); // the page may have been lost
        assertFalse(recorder.isOn(T + 3_600_000));
        recorder.stop();
        assertFalse(recorder.isOn(T + 5000));
        assertEquals("none", link.saved.get("mode"));

        link.saved = Events.map("session", "visit0002", "seq", 2000, "view", 3, "mode", "all");
        recorder.visit("device0001", "visit0002", T, wanted(1, 0), 0);
        assertFalse(recorder.isOn(T));
        link.saved = Events.map("session", "visit0003", "seq", "x", "view", null, "mode", "other");
        recorder.visit("device0001", "visit0003", T, wanted(1, 0), 0);
        assertFalse(recorder.isOn(T));
    }

    @Test
    void wifiOnlyIsSaidToTheQueueAndNonsenseIsOff() {
        Map<String, Object> w = wanted(1, 0);
        w.put("wifi_only", true);
        recorder.visit("device0001", "visit0001", T, w, 0);
        assertEquals(true, link.wifiOnly);
        assertEquals(null, Wanted.read(wanted(Double.NaN, 7)));
        assertEquals(null, Wanted.read(Events.map("enabled", "yes", "sample_rate", 1)));
        assertEquals(null, Wanted.read(Events.map("enabled", true, "sample_rate", "1")));
        assertTrue(Wanted.patterns(Arrays.asList(1, " ", null)).isEmpty());
    }
}
