package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotEquals;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.ByteArrayOutputStream;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.util.AbstractMap;
import java.util.ArrayList;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.logging.Logger;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

/**
 * An app object that throws when read: no call throws the error back into the app, and what is lost is only what
 * cannot be read, never the whole request.
 */
@SuppressWarnings("unchecked")
class HostileInputTest {
    FakeIngest ingest;
    ByteArrayOutputStream err;
    Client client;

    @BeforeEach
    void setUp() throws Exception {
        ingest = new FakeIngest();
        err = new ByteArrayOutputStream();
    }

    @AfterEach
    void tearDown() {
        client.close(500);
        ingest.close();
    }

    Client start(FitaOptions o) {
        client = new Client(new PrintStream(err, true, StandardCharsets.UTF_8), name -> null);
        client.init(o);
        return client;
    }

    FitaOptions options() {
        return new FitaOptions().key(ClientTest.KEY).host(ingest.url).julBridge(false).flushOnExit(false).captureUncaught(false);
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
        public int hashCode() {
            throw new IllegalStateException("hashCode");
        }

        @Override
        public boolean equals(Object other) {
            throw new IllegalStateException("equals");
        }

        @Override
        public String toString() {
            throw new IllegalStateException("toString");
        }
    }

    /** An app text (like a GString or a lazy text) that fails when read. */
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
            throw new IllegalStateException("the database session is already closed");
        }
    }

    /** An app map that another thread changes while it is read: it gives the first field and breaks. */
    static Map<String, Object> breaksInTheMiddle(String key, Object value) {
        return new AbstractMap<>() {
            @Override
            public Set<Map.Entry<String, Object>> entrySet() {
                return new java.util.AbstractSet<>() {
                    @Override
                    public int size() {
                        return 2;
                    }

                    @Override
                    public Iterator<Map.Entry<String, Object>> iterator() {
                        return new Iterator<>() {
                            private boolean first = true;

                            @Override
                            public boolean hasNext() {
                                return true;
                            }

                            @Override
                            public Map.Entry<String, Object> next() {
                                if (!first) throw new java.util.ConcurrentModificationException();
                                first = false;
                                return Map.entry(key, value);
                            }
                        };
                    }
                };
            }
        };
    }

    List<Map<String, Object>> logs() throws Exception {
        assertTrue(client.flush(3000));
        return ingest.items("/v1/logs");
    }

    @Test
    void anUnreadableValueHidesOnlyItsOwnField() throws Exception {
        Client c = start(options());
        Map<String, Object> fields = new LinkedHashMap<>();
        fields.put("order", 7);
        fields.put("customer", new LazyText());
        fields.put("token", new LazyText());
        fields.put("list", List.of("a", new LazyText()));
        fields.put("failure", new Unreadable());
        c.log("info", "charged", fields);
        c.fromLogger("info", "through the library", fields, "app", 0, new Unreadable());
        List<Map<String, Object>> got = logs();
        assertEquals(2, got.size(), err.toString(StandardCharsets.UTF_8));
        for (Map<String, Object> log : got) {
            assertEquals(7L, log.get("order"));
            assertEquals("<LazyText>", log.get("customer"));
            assertEquals("[redacted]", log.get("token"));
            assertEquals(List.of("a", "<LazyText>"), log.get("list"));
            assertEquals("HostileInputTest$Unreadable", ((Map<String, Object>) log.get("failure")).get("name"));
        }
        assertEquals("HostileInputTest$Unreadable", ((Map<String, Object>) got.get(1).get("error")).get("name"));
    }

    @Test
    void theMapThatBreaksInTheMiddleSendsWhatWasRead() throws Exception {
        Client c = start(options());
        c.log("info", "charged", breaksInTheMiddle("order", 7));
        assertNotNull(c.captureError(new IllegalStateException("x"), breaksInTheMiddle("order", 7)));
        c.track("purchased", breaksInTheMiddle("order", 7));
        c.identify("u_1", breaksInTheMiddle("email", "ana@example.com"));
        assertEquals(7L, logs().get(0).get("order"));
        assertEquals(Map.of("order", 7L), ingest.errors().get(0).get("extra"));
        List<Map<String, Object>> events = ingest.items("/v1/events");
        assertEquals(Map.of("order", 7L), events.get(0).get("properties"));
        assertEquals(Map.of("email", "ana@example.com"), events.get(1).get("traits"));
    }

    @Test
    void theErrorThatCannotBeReadStillArrives() throws Exception {
        Client c = start(options());
        assertNotNull(c.captureError(new Unreadable(), null));
        assertNotNull(c.captureUnhandled(new Unreadable(), "spring", null));
        Unreadable cause = new Unreadable();
        assertNotNull(c.captureUnhandled(new IllegalStateException("gateway down", cause), "spring", null));
        String sent = c.captureUnhandled(cause, "spring", null);
        assertNotNull(sent, "the cause is another error, and was not sent on its own");
        assertEquals(sent, c.captureUnhandled(new RuntimeException("wrapper", cause), "spring", null), "now the cause was already sent");
        assertTrue(c.flush(3000));
        assertEquals(4, ingest.errors().size());
    }

    @Test
    void twoErrorsThatAreEqualAreTwoErrors() throws Exception {
        final class SameCode extends RuntimeException {
            private static final long serialVersionUID = 1L;

            @Override
            public boolean equals(Object other) {
                return other instanceof SameCode;
            }

            @Override
            public int hashCode() {
                return 1;
            }
        }
        Client c = start(options());
        SameCode first = new SameCode();
        String id = c.captureUnhandled(first, "spring", null);
        assertNotNull(id);
        String other = c.captureUnhandled(new SameCode(), "spring", null);
        assertNotEquals(id, other, "another error, with the same code");
        assertEquals(id, c.captureUnhandled(first, "spring", null), "the same object, again");
    }

    @Test
    void theErrorOfTheBeforeSendThatCannotBeReadDoesNotStopTheSend() throws Exception {
        Client c = start(options().beforeSend(item -> {
            throw new Unreadable();
        }));
        c.log("info", "charged", null);
        assertEquals("charged", logs().get(0).get("message"));
        assertTrue(err.toString(StandardCharsets.UTF_8).contains("beforeSend threw an error"));
    }

    @Test
    void theInternalErrorThatCannotBeReadDoesNotReachTheApp() {
        Client c = start(options());
        Number broken = new Number() {
            private static final long serialVersionUID = 1L;

            @Override
            public int intValue() {
                return 0;
            }

            @Override
            public long longValue() {
                return 0;
            }

            @Override
            public float floatValue() {
                return 0;
            }

            @Override
            public double doubleValue() {
                throw new Unreadable();
            }
        };
        c.metric("queue", broken, null, null, null); // it must not throw
        assertTrue(err.toString(StandardCharsets.UTF_8).contains("internal error in metric"));
    }

    @Test
    void theLabelThatCannotBeReadStaysOutAndTheMetricGoes() throws Exception {
        Client c = start(options().metrics("app"));
        c.metric("orders", 1, Map.of("gateway", "pix", "customer", new LazyText()), MetricType.COUNTER, null);
        assertTrue(c.flush(3000));
        assertEquals(Map.of("gateway", "pix"), ingest.points().get(0).labels);
    }

    @Test
    void theJulParameterThatCannotBeReadSendsTheTemplate() throws Exception {
        Client c = start(options().julBridge(true));
        Object endless = new Object() {
            @Override
            public String toString() {
                throw new StackOverflowError();
            }
        };
        java.util.logging.LogRecord record = new java.util.logging.LogRecord(java.util.logging.Level.INFO, "order {0} paid");
        record.setParameters(new Object[] {endless});
        record.setLoggerName("shop");
        // straight to Fita's handler: the JDK's console one would throw the error into the app, with or without Fita
        for (java.util.logging.Handler h : Logger.getLogger("").getHandlers()) if (h instanceof JulBridge) h.publish(record);
        assertEquals("order {0} paid", logs().get(0).get("message"));
        assertFalse(ingest.received.isEmpty());
        c.close(10);
    }

    @Test
    void theToStringThatLogsDoesNotLoop() throws Exception {
        Client c = start(options());
        List<String> read = new ArrayList<>();
        Object logs = new Object() {
            @Override
            public String toString() {
                read.add("read");
                c.log("info", "from inside toString", null);
                return "order 7";
            }
        };
        c.log("info", "charged", Map.of("order", logs));
        List<Map<String, Object>> got = logs();
        assertEquals(1, got.size());
        assertEquals("order 7", got.get(0).get("order"));
        assertFalse(read.isEmpty());
    }
}
