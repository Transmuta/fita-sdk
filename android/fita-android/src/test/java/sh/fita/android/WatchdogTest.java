package sh.fita.android;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static sh.fita.android.Fakes.eventually;

import java.io.File;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

/** The ANR watchdog, with a fake main thread: it answers when the test lets it. */
class WatchdogTest {
    private static final long TIMEOUT = 100;
    private static final long STEP = 10;

    @TempDir File tmp;
    final Fakes.FakeTransport net = new Fakes.FakeTransport();
    volatile boolean frozen;
    Client client;
    Watchdog watchdog;

    @BeforeEach
    void start() {
        client = new Client(new Fakes.FakePlatform(tmp), net);
        client.init(new FitaOptions().key(ClientTest.KEY).host("http://127.0.0.1:9"));
        watchdog = new Watchdog(client, TIMEOUT, STEP) {
            @Override
            void ask(Runnable answer) {
                if (!frozen) answer.run();
            }
        };
    }

    @AfterEach
    void stop() {
        watchdog.stop();
        client.close(0);
    }

    int reports() {
        return net.to("/api/1/envelope/").size();
    }

    @Test
    void eachHangIsSentOnlyOnce() throws Exception {
        watchdog.resume();
        Thread.sleep(3 * TIMEOUT);
        assertEquals(0, reports(), "while it answers, nothing");
        frozen = true;
        assertTrue(eventually(() -> reports() == 1));
        Thread.sleep(3 * TIMEOUT);
        assertEquals(1, reports(), "the same hang does not count again");
        Map<String, Object> event = net.errors().get(0);
        assertEquals("ANR", AppTest.mechanism(event));
        assertTrue(event.toString().contains("the main thread was blocked"), event.toString());
    }

    @Test
    void afterAnAnswerTheNextHangCounts() throws Exception {
        frozen = true;
        // the late answer is that of the message the main thread still had in its queue
        Runnable[] late = new Runnable[1];
        watchdog.stop();
        watchdog = new Watchdog(client, TIMEOUT, STEP) {
            @Override
            void ask(Runnable answer) {
                late[0] = answer;
            }
        };
        watchdog.resume();
        assertTrue(eventually(() -> reports() == 1));
        late[0].run();
        assertTrue(eventually(() -> reports() == 2), "it came back, and hung again");
    }

    @Test
    void inTheBackgroundAndTurnedOffTheWatchdogRests() throws Exception {
        frozen = true;
        watchdog.resume();
        watchdog.pause();
        Thread.sleep(3 * TIMEOUT);
        assertEquals(0, reports(), "in the background, nothing");
        Thread running = FlagsTest.thread("fita-anr");
        assertNotNull(running);
        running.interrupt();
        running.join(3000);
        watchdog.resume();
        assertTrue(eventually(() -> reports() == 1), "the interrupted thread comes back with the app in the foreground");
        watchdog.stop();
        assertTrue(eventually(() -> FlagsTest.thread("fita-anr") == null));
        watchdog.resume();
        assertNull(FlagsTest.thread("fita-anr"), "turned off, it does not come back");
    }

    @Test
    void theErrorCarriesTheMainThreadStackAndNotTheWatchdogs() {
        StackTraceElement main = new StackTraceElement("com.shop.Cart", "total", "Cart.java", 7);
        ApplicationNotResponding e = new ApplicationNotResponding(5500, new StackTraceElement[] {main});
        assertEquals(List.of(main), List.of(e.getStackTrace()));
        assertEquals(0, new ApplicationNotResponding(5000, null).getStackTrace().length);
        assertFalse(e.getMessage().contains("5500"));
    }
}
