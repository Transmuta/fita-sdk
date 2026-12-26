package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertTimeoutPreemptively;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.ByteArrayOutputStream;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.AbstractMap;
import java.util.AbstractSet;
import java.util.Collections;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.TreeMap;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.logging.Level;
import java.util.logging.Logger;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import tools.jackson.databind.JsonNode;

/**
 * An object the app turned into text, through each door a text leaves by, and the field cap of a log. The cases of
 * the rule are in {@code contract/redact.json}; here, how Java writes its own.
 */
class ObjectInTextTest {
    static final String SECRET = "s3cret";

    /** A class with Lombok's toString. */
    static final class User {
        @Override
        public String toString() {
            return "User(name=ana, senha=" + SECRET + ", id=7)";
        }
    }

    static final String TEXT = "login " + new User() + " " + new TreeMap<>(Map.of("id", 7, "senha", SECRET))
            + " Login[senha=" + SECRET + ", id=7] {\"senha\":\"" + SECRET + "\"}";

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
        if (client != null) client.close(500);
        ingest.close();
    }

    Client start(FitaOptions o) {
        client = new Client(new PrintStream(err, true, StandardCharsets.UTF_8), name -> null);
        client.init(o.key(ClientTest.KEY).host(ingest.url).flushOnExit(false).captureUncaught(false));
        return client;
    }

    static Object clean(Object v) {
        return Redact.redact(v, Redact.Policy.defaults());
    }

    @Test
    void theWaysJavaWritesAnObject() {
        assertEquals("login User(name=ana, senha=[redacted], id=7) {id=7, senha=[redacted]} Login[senha=[redacted], id=7]"
                + " {\"senha\":\"[redacted]\"}", clean(TEXT));
        assertEquals("User(name=ana, senha=[redacted], id=7)", clean(new User()));
        assertEquals("[{senha=[redacted]}]", clean(List.of(Map.of("senha", SECRET)).toString()));
        assertEquals("{\"senha\":\"[redacted]\"}", clean(new JsonNode("{\"senha\":\"" + SECRET + "\"}")));
    }

    @Test
    void thePasswordOfAnObjectDoesNotLeaveByAnyDoor() throws Exception {
        Client c = start(new FitaOptions().metrics("app").julBridge(true));
        Map<String, Object> fields = new LinkedHashMap<>();
        fields.put("text", TEXT);
        fields.put("object", new User());
        fields.put("list", List.of(TEXT, new User()));
        fields.put("failure", new IllegalStateException(TEXT));
        fields.put(TEXT, 1);
        c.log("info", TEXT, fields);
        c.log("info", String.valueOf(new User()), null);
        c.fromLogger("info", TEXT, Map.of("account", new User()), "app", System.currentTimeMillis(), new IllegalStateException(TEXT));
        Logger.getLogger("app.Objects").log(Level.WARNING, "login {0}", new User());
        Logger.getLogger("app.Objects").log(Level.WARNING, TEXT, new IllegalStateException(TEXT));
        c.captureError(new IllegalStateException(TEXT, new IllegalArgumentException(TEXT)), fields);
        c.track(TEXT, fields);
        c.metric("logins " + TEXT, 1, Map.of("body", TEXT), MetricType.COUNTER, null);
        assertTrue(c.flush(5000));
        for (String path : List.of("/v1/logs", "/api/1/envelope/", "/v1/events", "/v1/metrics")) {
            assertFalse(ingest.at(path).isEmpty(), path);
            for (FakeIngest.Received r : ingest.at(path)) assertFalse(r.body.contains(SECRET), r.body);
        }
        assertEquals(5, ingest.items("/v1/logs").size());
    }

    @Test
    void theCeilingOf200FieldsIsOnlyForTheFieldsOfTheApp() throws Exception {
        ingest.rules = List.of(ClientTest.toggle("new-flow", List.of(ClientTest.EVERYONE), true));
        Client c = start(new FitaOptions().julBridge(false).release("1.2.3"));
        assertTrue(c.ready(5000));
        Map<String, Object> fields = new LinkedHashMap<>();
        for (int i = 0; i < 250; i++) fields.put("a" + i, i);
        fields.put("level", "from the app");
        c.withUser("u_1", null, () -> {
            c.flag("new-flow", false);
            c.fromLogger("info", "the message", fields, "app", System.currentTimeMillis(), null);
            return null;
        });
        assertTrue(c.flush(5000));
        Map<String, Object> log = ingest.items("/v1/logs").get(0);
        assertEquals("the message", log.get("message"));
        assertEquals("info", log.get("level"));
        assertEquals("1.2.3", log.get("release"));
        assertEquals("u_1", log.get("user_id"));
        assertEquals("app", log.get("logger"));
        assertEquals("on", log.get("flag.new-flow"));
        for (String name : List.of("dt", "service", "env")) assertNotNull(log.get(name), name);
        assertEquals(200 + 9, log.size());
        assertEquals(199L, log.get("a199"));
        assertFalse(log.containsKey("a200"));
    }

    @Test
    @SuppressWarnings("unchecked")
    void theCeilingInsideAFieldCountsEveryName() {
        Map<String, Object> inner = new LinkedHashMap<>();
        for (int i = 0; i < 250; i++) inner.put("a" + i, i);
        inner.put("message", "from the app");
        Map<String, Object> clean = Redact.redactItem("log", Map.of("body", inner), Redact.Policy.defaults());
        assertEquals(200, ((Map<String, Object>) clean.get("body")).size());
    }

    @Test
    void afterTheCloseNoExposureIsMade() throws Exception {
        ingest.rules = List.of(ClientTest.toggle("new-flow", List.of(ClientTest.EVERYONE), true));
        AtomicInteger seen = new AtomicInteger();
        Client c = start(new FitaOptions().julBridge(false).release("v1").beforeSend(item -> {
            seen.incrementAndGet();
            return item;
        }));
        assertTrue(c.ready(5000));
        c.close(1000);
        assertTrue(c.withUser("u_1", null, () -> c.flag("new-flow", false)));
        assertEquals(0, seen.get());
        assertEquals("", err.toString(StandardCharsets.UTF_8));
    }

    @Test
    @SuppressWarnings("unchecked")
    void aMapWithoutEndInAFieldStopsAtTheCeiling() {
        Map<String, Object> endless = new AbstractMap<String, Object>() {
            @Override
            public Set<Entry<String, Object>> entrySet() {
                return new AbstractSet<Entry<String, Object>>() {
                    @Override
                    public Iterator<Entry<String, Object>> iterator() {
                        return new Iterator<Entry<String, Object>>() {
                            private int next;

                            @Override
                            public boolean hasNext() {
                                return true;
                            }

                            @Override
                            public Entry<String, Object> next() {
                                return new SimpleEntry<>("k" + next++, 1);
                            }
                        };
                    }

                    @Override
                    public int size() {
                        return Integer.MAX_VALUE;
                    }
                };
            }
        };
        Map<String, Object> clean = assertTimeoutPreemptively(Duration.ofSeconds(5),
                () -> Redact.redactItem("log", Collections.singletonMap("body", endless), Redact.Policy.defaults()));
        assertEquals(200, ((Map<String, Object>) clean.get("body")).size());
    }
}
