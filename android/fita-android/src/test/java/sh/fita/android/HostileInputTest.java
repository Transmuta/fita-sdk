package sh.fita.android;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertTimeoutPreemptively;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static sh.fita.android.ClientTest.KEY;
import static sh.fita.android.ClientTest.map;

import java.io.File;
import java.time.Duration;
import java.util.AbstractMap;
import java.util.AbstractSet;
import java.util.ArrayList;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.NoSuchElementException;
import java.util.Set;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

/**
 * What the app passes that cannot be read, or that never ends: no call throws the error back into the app or
 * stops it, and what is lost is only what cannot be read, and never the whole request.
 */
@SuppressWarnings("unchecked")
class HostileInputTest {
    @TempDir File tmp;
    final Fakes.FakeTransport net = new Fakes.FakeTransport();
    Fakes.FakePlatform device;
    Client client;

    Client start(FitaOptions o) {
        device = new Fakes.FakePlatform(new File(tmp, "fita"));
        client = new Client(device, net);
        client.init(o.key(KEY).host("http://127.0.0.1:9"));
        return client;
    }

    @AfterEach
    void close() {
        client.close(0);
    }

    /** An app error that cannot be read in any way. */
    static final class Unreadable extends RuntimeException {
        private static final long serialVersionUID = 1L;

        @Override
        public String getMessage() {
            throw new IllegalStateException("getMessage");
        }

        @Override
        public synchronized Throwable getCause() {
            throw new IllegalStateException("getCause");
        }

        @Override
        public StackTraceElement[] getStackTrace() {
            throw new IllegalStateException("getStackTrace");
        }

        @Override
        public String toString() {
            throw new IllegalStateException("toString");
        }
    }

    /** An app text that is only built when it is read, and fails. */
    static final class LazyText implements CharSequence {
        @Override
        public int length() {
            return 1;
        }

        @Override
        public char charAt(int index) {
            return 'x';
        }

        @Override
        public CharSequence subSequence(int start, int end) {
            return this;
        }

        @Override
        public String toString() {
            throw new IllegalStateException("the database is already closed");
        }
    }

    /** An object whose text is null. */
    static final class NullText {
        @Override
        public String toString() {
            return null;
        }
    }

    /** A map that hands over {@code good} fields and then does {@code then} (throws, or goes on forever). */
    static Map<String, Object> fields(int good, Runnable then) {
        return new AbstractMap<String, Object>() {
            @Override
            public Set<Map.Entry<String, Object>> entrySet() {
                return new AbstractSet<Map.Entry<String, Object>>() {
                    @Override
                    public int size() {
                        return good;
                    }

                    @Override
                    public Iterator<Map.Entry<String, Object>> iterator() {
                        return new Iterator<Map.Entry<String, Object>>() {
                            private int n;

                            @Override
                            public boolean hasNext() {
                                return true;
                            }

                            @Override
                            public Map.Entry<String, Object> next() {
                                if (n++ >= good) then.run();
                                return new SimpleEntry<>(n == 1 ? "email" : "field", "ana@example.com");
                            }
                        };
                    }
                };
            }
        };
    }

    static Map<String, Object> breaksAfter(int good) {
        return fields(good, () -> {
            throw new NoSuchElementException("another thread changed the map");
        });
    }

    List<Map<String, Object>> logs() throws Exception {
        assertTrue(client.flush(3000));
        return net.items("/v1/logs");
    }

    @Test
    void aValueThatCannotBeReadOnlyHidesItsOwnField() throws Exception {
        Client c = start(new FitaOptions());
        Map<String, Object> inner = new LinkedHashMap<>();
        inner.put("good", 1);
        inner.put("bad", new LazyText());
        Map<Object, Object> keys = new LinkedHashMap<>();
        keys.put(new NullText(), 1);
        keys.put("good", 2);
        Map<String, Object> f = map("order", 7, "customer", new LazyText(), "token", new LazyText(), "null", new NullText(),
                "list", List.of("a", new LazyText()), "inner", inner, "keys", keys, "error", new Unreadable());
        c.log("info", "charged", f);
        Map<String, Object> log = logs().get(0);
        assertEquals("charged", log.get("message"), log.toString());
        assertEquals(7L, log.get("order"));
        assertEquals("<LazyText>", log.get("customer"));
        assertEquals("[redacted]", log.get("token"));
        assertEquals("<NullText>", log.get("null"));
        assertEquals(List.of("a", "<LazyText>"), log.get("list"));
        assertEquals(map("good", 1L, "bad", "<LazyText>"), log.get("inner"));
        assertEquals(map("<NullText>", 1L, "good", 2L), log.get("keys"));
        assertEquals("HostileInputTest$Unreadable", ((Map<String, Object>) log.get("error")).get("name"));
    }

    @Test
    void aMapThatBreaksInTheMiddleSendsWhatCouldBeRead() throws Exception {
        Client c = start(new FitaOptions());
        c.log("info", "charged", breaksAfter(1));
        assertNotNull(c.captureError(new IllegalStateException("x"), breaksAfter(1)));
        c.track("purchased", breaksAfter(1));
        Map<String, Object> traits = breaksAfter(1);
        c.identify("u_4932", traits);
        Map<String, Object> read = map("email", "ana@example.com");
        assertEquals("ana@example.com", logs().get(0).get("email"));
        assertEquals(read, net.errors().get(0).get("extra"));
        List<Map<String, Object>> events = net.items("/v1/events");
        assertEquals(read, events.get(0).get("properties"));
        assertEquals("identify", events.get(1).get("type"));
        assertEquals("u_4932", events.get(1).get("person_id"), "the user counts, even without their data");
    }

    @Test
    void anErrorThatCannotBeReadArrivesAllTheSame() throws Exception {
        Client c = start(new FitaOptions());
        assertNotNull(c.captureError(new Unreadable(), null));
        assertNotNull(c.captureError(new IllegalStateException("gateway down", new Unreadable()), null));
        c.uncaught(new Unreadable());
        assertTrue(c.flush(3000));
        assertEquals(3, net.errors().size());
    }

    @Test
    void aBeforeSendErrorThatCannotBeReadDoesNotReachTheApp() throws Exception {
        Client c = start(new FitaOptions().beforeSend(item -> {
            throw new Unreadable();
        }));
        c.log("info", "charged", null);
        assertEquals("charged", logs().get(0).get("message"));
        assertTrue(device.printedText().contains("beforeSend threw an error"), device.printedText());
    }

    @Test
    void anInternalErrorThatCannotBeReadDoesNotReachTheApp() {
        Client c = start(new FitaOptions().beforeSend(item -> new AbstractMap<String, Object>() {
            @Override
            public Object get(Object key) {
                throw new Unreadable();
            }

            @Override
            public Set<Map.Entry<String, Object>> entrySet() {
                throw new Unreadable();
            }
        }));
        c.log("info", "charged", null); // it must not throw
        c.track("purchased", null);
        c.captureError(new RuntimeException("x"), null);
        assertTrue(device.printedText().contains("internal error in info"), device.printedText());
    }

    @Test
    void whatNeverEndsDoesNotStopTheApp() throws Exception {
        Client c = start(new FitaOptions());
        Iterable<Object> endless = () -> new Iterator<Object>() {
            @Override
            public boolean hasNext() {
                return true;
            }

            @Override
            public Object next() {
                return "x";
            }
        };
        List<Object> cycle = new ArrayList<>();
        cycle.add(cycle);
        Map<String, Object> self = new LinkedHashMap<>();
        self.put("me", self);
        assertTimeoutPreemptively(Duration.ofSeconds(5), () -> {
            c.log("info", "the list", map("endless", endless, "cycle", cycle, "map", self));
            c.log("info", "the map", fields(1, () -> {}));
            c.track("purchased", fields(1, () -> {}));
        });
        List<Map<String, Object>> logs = logs();
        assertEquals(100, ((List<Object>) logs.get(0).get("endless")).size());
        assertEquals(List.of("[circular]"), logs.get(0).get("cycle"));
        assertEquals(map("me", "[circular]"), logs.get(0).get("map"));
        assertEquals("the map", logs.get(1).get("message"));
    }

    @Test
    void aVeryDeepPasswordDoesNotLeave() throws Exception {
        Client c = start(new FitaOptions());
        Object deep = map("senha", "must-not-leak", "text", "token=must-not-leak");
        for (int i = 0; i < 12; i++) deep = i % 2 == 0 ? map("n", deep, "senha", "must-not-leak") : List.of(deep);
        c.log("info", "deep", map("a", deep));
        c.track("deep", map("a", deep));
        c.captureError(new RuntimeException("Authorization: Bearer must-not-leak-1234"), map("a", deep));
        assertTrue(c.flush(3000));
        assertEquals(3, net.sent.size());
        for (Fakes.Sent s : net.sent) assertFalse(s.body.contains("must-not-leak"), s.body);
    }

    @Test
    void aToStringThatCallsTheSdkDoesNotComeBackToIt() throws Exception {
        Client c = start(new FitaOptions());
        c.log("info", "charged", map("order", new Object() {
            @Override
            public String toString() {
                c.log("info", "from inside toString", null);
                return "order 7";
            }
        }));
        List<Map<String, Object>> logs = logs();
        assertEquals(1, logs.size());
        assertEquals("order 7", logs.get(0).get("order"));
    }

    @Test
    void aDeviceThatDoesNotAnswerDoesNotStopTheSdk() throws Exception {
        client = new Client(new Platform() {
            private <T> T fail() {
                throw new Unreadable();
            }

            @Override
            public File dir() {
                return fail();
            }

            @Override
            public void print(int priority, String message) {
                fail();
            }

            @Override
            public String packageName() {
                return fail();
            }

            @Override
            public String appVersion() {
                return fail();
            }

            @Override
            public String symbolsId() {
                return fail();
            }

            @Override
            public Map<String, Object> contexts() {
                return fail();
            }

            @Override
            public boolean isOffline() {
                return fail();
            }

            @Override
            public boolean isOnWifi() {
                return fail();
            }

            @Override
            public Object allowDisk() {
                return fail();
            }

            @Override
            public void restoreDisk(Object token) {
                fail();
            }

            @Override
            public void senderThread() {
                fail();
            }
        }, net);
        assertTrue(client.init(new FitaOptions().key(KEY).host("http://127.0.0.1:9")));
        assertTrue(client.ready(5000));
        client.log("info", "without the device", null);
        client.background();
        client.foreground();
        assertNotNull(client.captureError(new RuntimeException("x"), null));
        assertFalse(client.crashDir() != null);
        assertTrue(client.flush(3000));
        assertEquals("android", net.items("/v1/logs").get(0).get("service"));
        assertEquals(map(), net.errors().get(0).get("contexts"));
    }
}
