package sh.fita.android;

import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.File;
import java.io.IOException;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.stream.Stream;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

/**
 * The app with the real Fita on the network, and in trouble: mute (it accepts the connection and never
 * answers), down, or an address that leads nowhere. No call from the app may wait for it. And the key does not
 * show up in anything the SDK writes.
 */
class NetworkTest {
    static final String SECRET = "must-not-show-1234567890";
    static final String KEY = "fita_br_pub_" + SECRET;
    // well above what each call takes, and well below any wait for the network (10 s)
    static final long CALL_MS = 250;

    @TempDir File tmp;
    final List<AutoCloseable> open = new ArrayList<>();

    @AfterEach
    void close() throws Exception {
        Collections.reverse(open);
        for (AutoCloseable c : open) c.close();
    }

    /** Accepts and holds the connection, without answering. */
    private String mute(List<Socket> held) throws IOException {
        ServerSocket server = new ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"));
        open.add(() -> {
            for (Socket s : held) s.close();
            server.close();
        });
        Thread t = new Thread(() -> {
            try {
                while (true) held.add(server.accept());
            } catch (IOException e) {
                // closed
            }
        });
        t.setDaemon(true);
        t.start();
        return "http://127.0.0.1:" + server.getLocalPort();
    }

    private String down() throws IOException {
        try (ServerSocket s = new ServerSocket(0)) {
            return "http://127.0.0.1:" + s.getLocalPort();
        }
    }

    private static void quick(String what, Runnable call) {
        long start = System.nanoTime();
        call.run();
        long ms = (System.nanoTime() - start) / 1_000_000;
        assertTrue(ms < CALL_MS, what + " took " + ms + " ms");
    }

    private Fakes.FakePlatform everyCall(String host) {
        Fakes.FakePlatform device = new Fakes.FakePlatform(new File(tmp, "fita"));
        Client c = new Client(device, new Transport());
        open.add(() -> c.close(0));
        // the first call loads the classes: the second round is the one that measures the network
        quick("init", () -> assertTrue(c.init(new FitaOptions().key(KEY).host(host))));
        for (int i = 0; i < 3; i++) {
            String person = "u_" + i;
            quick("identify", () -> c.identify(person, Map.of("email", "ana@example.com")));
            quick("flag", () -> assertFalse(c.flag("new-checkout", false)));
            quick("variant", () -> c.variant("new-checkout", "x"));
            quick("track", () -> c.track("purchased", Map.of("revenue", 1)));
            quick("log", () -> c.log("error", "on air", null));
            quick("captureError", () -> assertNotNull(c.captureError(new RuntimeException("failed"), null)));
            quick("screen", () -> c.screen("checkout" + person));
            quick("background", c::background);
            quick("foreground", c::foreground);
            quick("appOpen", () -> c.appOpen(true, 10));
            quick("anr", () -> c.anr(new RuntimeException("stopped")));
            quick("consent", () -> c.consent(true));
            quick("scope", () -> c.scope(person, null, "checkout"));
            quick("crashDir", c::crashDir);
        }
        // the ones that wait on purpose respect the caller's timeout
        quick("ready(100)", () -> assertFalse(c.ready(100)));
        quick("flush(100)", () -> assertFalse(c.flush(100)));
        long start = System.nanoTime();
        c.uncaught(new RuntimeException("escaped"));
        long ms = (System.nanoTime() - start) / 1_000_000;
        assertTrue(ms < Lanes.CRASH_WAIT_MS + 500, "the error that closes the app waited " + ms + " ms");
        start = System.nanoTime();
        assertFalse(c.close(100));
        ms = (System.nanoTime() - start) / 1_000_000;
        assertTrue(ms < 600, "close(100) took " + ms + " ms");
        return device;
    }

    @Test
    void withAMuteFitaNoCallWaits() throws Exception {
        List<Socket> held = new CopyOnWriteArrayList<>();
        everyCall(mute(held));
        assertTrue(held.size() > 0, "the mute Fita received the connection");
    }

    @Test
    void withFitaDownNoCallWaits() throws Exception {
        everyCall(down());
    }

    @Test
    void withAnAddressThatDoesNotExistNoCallWaits() {
        // the name lookup and the connection are on the SDK's thread; .invalid never exists, and 192.0.2.1
        // never answers
        everyCall("https://fita.invalid");
        everyCall("https://192.0.2.1");
    }

    @Test
    void theKeyDoesNotShowUpInAnythingTheSdkWrites() throws Exception {
        List<Socket> held = new CopyOnWriteArrayList<>();
        Fakes.FakePlatform device = new Fakes.FakePlatform(new File(tmp, "fita"));
        FitaOptions options = new FitaOptions().key(KEY).host(mute(held));
        Client c = new Client(device, new Transport());
        open.add(() -> c.close(0));
        c.init(options);
        c.init(options);
        // the app sends along, by mistake, what holds the key
        Map<String, Object> fields = Map.of("options", options, "client", c, "list", List.of(options, Keys.parseKey(KEY)));
        c.log("error", "with the client", fields);
        c.log("error", "with the options: " + options, null);
        c.captureError(new RuntimeException("failed with " + options + " " + c, new IllegalStateException("" + Keys.parseKey(KEY))), fields);
        c.track("purchased", fields);
        assertFalse(c.flush(300));
        c.background();
        StringBuilder seen = new StringBuilder(device.printedText());
        seen.append(options).append(c).append(Keys.parseKey(KEY));
        for (String bad : new String[] {"fita_br_sec_" + SECRET, "fita_br_api_" + SECRET, "fita_xx1_pub_" + SECRET, SECRET}) {
            Fakes.FakePlatform other = new Fakes.FakePlatform(null);
            Client refused = new Client(other, new Transport());
            refused.init(new FitaOptions().key(bad));
            assertFalse(refused.isActive());
            seen.append(other.printedText());
        }
        for (Thread t : Thread.getAllStackTraces().keySet()) seen.append(t.getName());
        c.close(0); // what was being written finishes: a file does not change its name in the middle of the walk
        int files = 0;
        try (Stream<Path> all = Files.walk(device.dir.toPath())) {
            for (Path f : all.filter(Files::isRegularFile).toList()) {
                files++;
                seen.append(f).append(new String(Files.readAllBytes(f), StandardCharsets.UTF_8));
            }
        }
        assertTrue(files >= 4, "the queue went to the device: " + files);
        assertFalse(seen.toString().contains(SECRET), () -> seen.substring(Math.max(0, seen.indexOf(SECRET) - 200), seen.indexOf(SECRET)));
    }
}
