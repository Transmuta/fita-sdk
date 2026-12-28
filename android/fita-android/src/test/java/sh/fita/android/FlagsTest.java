package sh.fita.android;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertTimeoutPreemptively;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static sh.fita.android.ClientTest.KEY;
import static sh.fita.android.Fakes.eventually;

import java.io.File;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

/** The flag fetch: what Fita may answer, the user who changes in the middle, and what applies afterwards. */
@SuppressWarnings("unchecked")
class FlagsTest {
    @TempDir File tmp;
    final List<Client> clients = new ArrayList<>();
    Fakes.FakeTransport net = new Fakes.FakeTransport();
    Fakes.FakePlatform device;

    Client start() {
        return start(new FitaOptions());
    }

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
    }

    static Thread thread(String name) {
        for (Thread t : Thread.getAllStackTraces().keySet()) if (t.getName().equals(name) && t.isAlive()) return t;
        return null;
    }

    @Test
    void afterCloseTheLastResponseApplies() throws Exception {
        List<Object> seen = Collections.synchronizedList(new ArrayList<>());
        Client c = start(new FitaOptions().beforeSend(item -> {
            seen.add(item.get("type"));
            return item;
        }));
        assertTrue(c.ready(5000));
        assertTrue(c.close(5000));
        net.sent.clear();
        seen.clear();
        assertTrue(c.flag("new-checkout", false));
        assertEquals("true", c.variant("new-checkout", "x"));
        assertTrue(c.ready(0));
        assertFalse(c.flag("other", false));
        assertTrue(net.sent.isEmpty() && seen.isEmpty(), "and nothing else leaves, not even the exposure");
    }

    @Test
    void closeReleasesWhoeverWaitsForTheFlags() throws Exception {
        net.offline = true;
        Client c = start();
        Thread closer = new Thread(() -> {
            try {
                Thread.sleep(100);
            } catch (InterruptedException e) {
                return;
            }
            c.close(0);
        });
        closer.start();
        assertTimeoutPreemptively(Duration.ofSeconds(5), () -> assertFalse(c.ready(60_000)));
        closer.join();
    }

    @Test
    void aHugeTimeoutWaits() throws Exception {
        net.flagsDelayMs = 100;
        Client c = start();
        assertTrue(c.ready(Long.MAX_VALUE));
        c.log("info", "x", null);
        assertTrue(c.flush(Long.MAX_VALUE));
        c.log("info", "y", null);
        assertTrue(c.close(TimeUnit.DAYS.toMillis(365_000_000L)));
        assertEquals(2, net.items("/v1/logs").size());
    }

    @Test
    void whoeverIsInterruptedWhileWaitingStaysInterrupted() {
        net.offline = true;
        Client c = start();
        Thread.currentThread().interrupt();
        assertFalse(c.ready(5000));
        assertTrue(Thread.interrupted());
    }

    @Test
    void theInterruptedThreadKeepsFetching() throws Exception {
        Client c = start();
        assertTrue(c.ready(5000));
        Thread t = thread("fita-flags");
        assertNotNull(t);
        t.interrupt();
        Thread.sleep(50);
        c.identify("u_4932", null);
        assertTrue(c.ready(5000), "the new user also gets their response");
    }

    @Test
    void aRejectionWarnsAndIsNotRepeated() throws Exception {
        net.flagsStatus = 401;
        Client c = start();
        assertTrue(eventually(() -> device.printedText().contains("the flags were rejected (401)")));
        net.flagsStatus = 302;
        c.identify("u_4932", null);
        assertTrue(eventually(() -> net.flagRequests.size() == 2));
        net.flagsStatus = 404;
        c.identify("u_4933", null);
        assertTrue(eventually(() -> net.flagRequests.size() == 3));
        Thread.sleep(1200); // longer than the first backoff of a retry
        assertEquals(3, net.flagRequests.size());
        assertFalse(c.ready(0));
    }

    @Test
    void aFailureIsRetried() throws Exception {
        net.flagsStatus = 500;
        Client c = start();
        assertFalse(c.ready(200));
        net.flagsStatus = 200;
        net.flagsBody = "this is not JSON";
        assertTrue(eventually(() -> net.flagRequests.size() >= 2));
        net.flagsBody = "{\"flags\":{\"a\":{\"variant\":\"blue\"},\"b\":7,\"c\":{\"value\":\"x\"}}}";
        assertTrue(c.ready(8000));
        assertEquals("blue", c.variant("a", "x"));
        assertEquals("x", c.variant("b", "x"));
        assertEquals("x", c.variant("c", "x"));
    }

    @Test
    void theUserWhoChangesInTheMiddleGetsTheirOwn() throws Exception {
        net = new Fakes.FakeTransport() {
            @Override
            Response call(String url, Map<String, String> headers, byte[] body, int limit) throws IOException {
                Response r = super.call(url, headers, body, limit);
                boolean anonymous = !new String(body, StandardCharsets.UTF_8).contains("u_4932");
                String variant = anonymous ? "the-previous-one" : "theirs";
                return new Response(r.status, ("{\"flags\":{\"a\":{\"variant\":\"" + variant + "\"}}}").getBytes(StandardCharsets.UTF_8));
            }
        };
        net.flagsDelayMs = 150;
        Client c = start();
        assertTrue(eventually(() -> net.flagRequests.size() == 1));
        c.identify("u_4932", null);
        assertTrue(c.ready(5000));
        assertEquals("theirs", c.variant("a", "x"));
    }

    @Test
    void theSavedOnesOfAnotherUserOrTooOldDoNotApply() throws Exception {
        Client c = start();
        c.identify("u_4932", null);
        assertTrue(c.ready(5000));
        assertTrue(eventually(() -> saved().contains("production:u_4932")));
        c.close(1000);
        String mine = saved();
        net = new Fakes.FakeTransport();
        net.offline = true;
        Client again = start();
        assertFalse(again.ready(0), "the saved ones belong to the user who was identified, and now it is nobody");
        again.identify("u_4932", null);
        assertTrue(again.ready(0));
        again.close(0);
        long old = System.currentTimeMillis() - 25 * 3_600_000L;
        Files.write(flagsFile().toPath(), mine.replaceFirst("\"at\":[0-9]+", "\"at\":" + old).getBytes(StandardCharsets.UTF_8));
        Client later = start();
        later.identify("u_4932", null);
        assertFalse(later.ready(0), "past 24 h");
        assertFalse(later.flag("new-checkout", false));
    }

    @Test
    void whoeverClosesRightAfterTheFlagsArriveFindsThemOnTheNextLaunch() throws Exception {
        // many, so that writing them takes a while
        StringBuilder many = new StringBuilder("{\"flags\":{\"new-checkout\":{\"variant\":\"on\"}");
        for (int i = 0; i < 1000; i++) many.append(",\"f").append(i).append("\":{\"variant\":\"on\"}");
        net.flagsBody = many.append("}}").toString();
        for (int i = 0; i < 20; i++) {
            tmp = Files.createDirectory(new File(tmp, "launch").toPath()).toFile();
            Client c = start();
            // the device's copy as it is at the moment the app knows of them, when the process may die
            assertTrue(c.ready(5000));
            assertTrue(saved().contains("\"f999\""), "launch " + i);
        }
        net.offline = true;
        Client again = start();
        assertTrue(again.ready(0) && again.flag("new-checkout", false));
    }

    // a pipe in place of the file being written: whoever writes waits until someone reads
    private Client startWithTheWriteHeld() throws Exception {
        File dir = new File(tmp, "fita");
        assertTrue(dir.mkdirs());
        assertEquals(0, new ProcessBuilder("mkfifo", new File(dir, "flags" + Disk.HALF).getPath()).start().waitFor());
        Client c = start();
        assertTrue(eventually(() -> net.flagRequests.size() == 1));
        return c;
    }

    private String letItWrite() throws IOException {
        return new String(Files.readAllBytes(new File(new File(tmp, "fita"), "flags" + Disk.HALF).toPath()), StandardCharsets.UTF_8);
    }

    @Test
    void nobodyKnowsOfTheFlagsBeforeTheDeviceHasThemAndTheAppNeverWaitsForTheDisk() throws Exception {
        Client c = startWithTheWriteHeld();
        assertFalse(c.ready(300), "the disk is slow, and whoever waits has their own timeout");
        assertTimeoutPreemptively(Duration.ofSeconds(1), () -> assertFalse(c.flag("new-checkout", false)));
        assertTrue(letItWrite().contains("new-checkout"));
        assertTrue(c.ready(5000) && c.flag("new-checkout", false));
    }

    @Test
    void consentWithdrawnDuringTheWriteLeavesNothingOnTheDevice() throws Exception {
        Client c = startWithTheWriteHeld();
        Thread.sleep(100);
        c.consent(false);
        letItWrite();
        assertTrue(c.ready(5000));
        assertFalse(flagsFile().exists());
    }

    private File flagsFile() {
        return new File(new File(tmp, "fita"), "flags");
    }

    private String saved() {
        try {
            return new String(Files.readAllBytes(flagsFile().toPath()), StandardCharsets.UTF_8);
        } catch (IOException e) {
            return "";
        }
    }
}
