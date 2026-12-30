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
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;
import sh.fita.android.Fakes.FakePlatform;
import sh.fita.android.Fakes.FakeTransport;

/** What the SDK tells whoever takes the pictures of the session recording, and what it takes from them. */
class ReplaysTest {
    private static final String ON = "{\"enabled\":true,\"sample_rate\":1}";

    @TempDir File tmp;
    final List<Client> clients = new ArrayList<>();
    final FakeTransport net = new FakeTransport();

    @AfterEach
    void close() {
        for (Client c : clients) c.close(0);
    }

    /** Whoever takes the pictures: writes down what it is told, and has one more chunk when it is turned off. */
    static class Pictures implements FitaBridge.ReplayListener {
        final List<String> told = Collections.synchronizedList(new ArrayList<>());
        final List<String> visits = Collections.synchronizedList(new ArrayList<>());
        volatile FitaBridge.ReplayLink link;

        @Override
        public void visit(String visitorId, String sessionId, long startedAt, Map<String, Object> wanted) {
            visits.add(visitorId + " " + sessionId + " " + startedAt);
            told.add(visitorId == null ? "nothing" : "visit " + wanted.get("sample_rate"));
        }

        @Override
        public void screen(String path) {
            told.add("screen " + path);
        }

        @Override
        public void error(String message, String where) {
            told.add("error " + message + " at " + where);
        }

        @Override
        public void foreground(boolean now) {
            told.add(now ? "front" : "back");
        }

        @Override
        public void closed() {
            told.add("closed");
            if (link != null) link.send(map("seq", 9));
        }
    }

    Client client(FitaOptions options) {
        Client c = new Client(new FakePlatform(new File(tmp, "fita")), net);
        clients.add(c);
        assertTrue(c.init(options.key(KEY).host("http://127.0.0.1:9")));
        return c;
    }

    Pictures on(Client c) throws Exception {
        Pictures p = new Pictures();
        p.link = c.onReplay(p);
        assertNotNull(p.link);
        assertTrue(eventually(() -> p.told.contains("visit 1")));
        p.link.open(false);
        return p;
    }

    /** Turning the SDK off does not wait for the recording to be sent: what is left goes when the app opens again. */
    @Test
    void theLastChunkIsKeptWhenTheSdkIsTurnedOff() throws Exception {
        net.replay = ON;
        Client c = client(new FitaOptions());
        Pictures p = on(c);
        assertTrue(c.close(3000));
        assertEquals("closed", p.told.get(p.told.size() - 1));
        p.link.send(map("seq", 10)); // too late
        on(client(new FitaOptions()));
        assertTrue(eventually(() -> net.to("/v1/replay").size() == 1), () -> "left: " + net.to("/v1/replay").size());
        assertEquals(map("seq", 9L).toString(), net.to("/v1/replay").get(0).json().toString());
    }

    @Test
    void withoutFitasAnswerThereIsNoVisit() throws Exception {
        Client c = client(new FitaOptions());
        Pictures p = new Pictures();
        assertNotNull(c.onReplay(p));
        assertTrue(eventually(() -> net.asked.get() > 0));
        c.flush(3000);
        assertTrue(p.told.stream().noneMatch(t -> t.startsWith("visit")), () -> p.told.toString());
    }

    @Test
    void withoutConsentNothingIsToldOfTheVisitAndNothingStays() throws Exception {
        net.replay = ON;
        Client c = client(new FitaOptions());
        Pictures p = on(c);
        net.offline = true;
        p.link.send(map("seq", 1));
        c.consent(false);
        assertEquals("nothing", p.told.get(p.told.size() - 1));
        p.link.send(map("seq", 2));
        net.offline = false;
        c.flush(3000);
        assertEquals(0, net.to("/v1/replay").size());
    }

    @Test
    void whenFitaRefusesItNothingElseIsRecorded() throws Exception {
        net.replay = ON;
        net.results.put("/v1/replay", new Transport.Result(false, false, -1, 403, "replay_off"));
        Client c = client(new FitaOptions());
        Pictures p = on(c);
        p.link.send(map("seq", 1));
        assertTrue(eventually(() -> p.told.contains("nothing")));
        p.link.send(map("seq", 2));
        c.flush(3000);
        assertEquals(1, net.to("/v1/replay").size());
    }

    @Test
    void theScreenAndTheErrorAreToldWithoutWhatIsSecret() throws Exception {
        net.replay = ON;
        Client c = client(new FitaOptions());
        Pictures p = on(c);
        c.scope("u_1", Collections.emptyMap(), "Checkout");
        c.failed("could not pay: password=hunter22", "Cart.kt:4");
        assertTrue(eventually(() -> p.told.stream().anyMatch(t -> t.startsWith("error "))));
        assertTrue(p.told.toString().contains("screen /Checkout") || p.told.toString().contains("screen /checkout"), () -> p.told.toString());
        assertTrue(!p.told.toString().contains("hunter22"), () -> p.told.toString());
        assertEquals("u_1", p.link.personId());
    }

    @Test
    void inDevelopmentNobodyIsAskedForPictures() {
        assertNull(client(new FitaOptions().env("development")).onReplay(new Pictures()));
    }

    @Test
    void onlyOneTakesThePictures() throws Exception {
        net.replay = ON;
        Client c = client(new FitaOptions());
        on(c);
        assertNull(c.onReplay(new Pictures()));
    }

    /** Back after half an hour, until the outer SDK says which visit it is now, it is nobody's: the old one is over. */
    @Test
    void theVisitOfTheOuterSdkEndsWithTheHalfHour() {
        Visit visit = new Visit(new Store(tmp), false);
        visit.replace("visitor01", "session01", 1);
        long now = System.currentTimeMillis();
        assertFalse(visit.resume(now + 1000));
        assertTrue(visit.consented());
        assertFalse(visit.resume(now + 1000 + 31 * 60_000));
        assertFalse(visit.consented());
        visit.replace("visitor01", "session02", 2);
        assertTrue(visit.consented());
        assertEquals("session02", visit.sessionId());
    }

    /** The line of the app's own that is closest to the error, and the message as it goes to Fita. */
    @Test
    void anErrorOfTheAppIsToldWithItsPlace() throws Exception {
        net.replay = ON;
        Client c = client(new FitaOptions());
        Pictures p = on(c);
        IllegalStateException empty = new IllegalStateException("cart is empty, token=abcdef123456");
        empty.setStackTrace(new StackTraceElement[] {new StackTraceElement("java.util.Optional", "get", "Optional.java", 9), new StackTraceElement("com.shop.Cart", "pay", "Cart.kt", 42)});
        c.captureError(empty, Collections.emptyMap());
        assertTrue(eventually(() -> p.told.stream().anyMatch(t -> t.startsWith("error "))));
        String told = p.told.stream().filter(t -> t.startsWith("error ")).findFirst().get();
        assertTrue(told.startsWith("error IllegalStateException: cart is empty"), told);
        assertTrue(told.endsWith(" at Cart.kt:42"), told);
        assertTrue(!told.contains("abcdef123456"), told);
    }

    /** React Native and Flutter bring the visit of their own SDK, and take it away when the user withdraws consent. */
    @Test
    void theVisitOfTheOuterSdkTakesThePlaceOfThisOne() throws Exception {
        net.replay = ON;
        Client c = client(new FitaOptions());
        Pictures p = on(c);
        c.visit("v_outer", "s_outer", 1_700_000_000_000L);
        assertTrue(eventually(() -> p.visits.contains("v_outer s_outer 1700000000000")), () -> p.visits.toString());
        p.link.save(map("session", "s_outer"));
        assertEquals("s_outer", p.link.saved().get("session"));
        assertEquals("production", p.link.env());
        c.visit(null, null, 0);
        assertTrue(eventually(() -> p.told.get(p.told.size() - 1).equals("nothing")));
        p.link.send(map("seq", 3));
        assertTrue(p.link.saved().isEmpty());
        c.flush(3000);
        assertEquals(0, net.to("/v1/replay").size());
    }
}
