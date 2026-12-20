package sh.fita.android;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertTimeoutPreemptively;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static sh.fita.android.ClientTest.KEY;
import static sh.fita.android.ClientTest.map;

import com.fasterxml.jackson.databind.JsonNode;
import java.io.File;
import java.time.Duration;
import java.util.AbstractMap;
import java.util.AbstractSet;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

/**
 * An object the app turned into text, through each door a text leaves by, and the field cap of a log. The cases
 * of the rule are in {@code contract/redact.json}; here, the way Android writes its own. The field is
 * {@code senha}, Portuguese for password, which is one of the names redaction looks for.
 */
@SuppressWarnings("unchecked")
class ObjectInTextTest {
    static final String SECRET = "s3cret";

    /** The toString of a Kotlin data class. */
    static final class User {
        @Override
        public String toString() {
            return "User(name=ana, senha=" + SECRET + ", id=7)";
        }
    }

    static final String TEXT = "login " + new User() + " Bundle[{senha=" + SECRET + ", id=7}] {\"senha\":\"" + SECRET + "\"}";

    @TempDir File tmp;
    final List<Client> clients = new ArrayList<>();
    final Fakes.FakeTransport net = new Fakes.FakeTransport();

    Client start(FitaOptions options) {
        Client c = new Client(new Fakes.FakePlatform(new File(tmp, "fita")), net);
        clients.add(c);
        c.init(options.key(KEY).host("http://127.0.0.1:9"));
        return c;
    }

    @AfterEach
    void close() {
        for (Client c : clients) c.close(0);
    }

    static Object clean(Object v) {
        return Redact.redact(v, Redact.Policy.defaults());
    }

    @Test
    void theWayAndroidWritesAnObject() {
        assertEquals("login User(name=ana, senha=[redacted], id=7) Bundle[{senha=[redacted], id=7}] {\"senha\":\"[redacted]\"}", clean(TEXT));
        assertEquals("User(name=ana, senha=[redacted], id=7)", clean(new User()));
        assertEquals("{\"senha\":\"[redacted]\"}", clean(new JsonNode("{\"senha\":\"" + SECRET + "\"}")));
    }

    @Test
    void anObjectsPasswordLeavesThroughNoDoor() throws Exception {
        Client c = start(new FitaOptions());
        Map<String, Object> fields = map("text", TEXT, "object", new User(), "list", Collections.singletonList(new User()),
                "error", new IllegalStateException(TEXT), TEXT, 1);
        c.log("info", TEXT, fields);
        c.log("info", String.valueOf(new User()), null);
        c.captureError(new IllegalStateException(TEXT, new IllegalArgumentException(TEXT)), fields);
        c.track(TEXT, fields);
        assertTrue(c.flush(5000));
        for (String path : new String[] {"/v1/logs", "/api/1/envelope/", "/v1/events"}) assertFalse(net.to(path).isEmpty(), path);
        for (Fakes.Sent s : net.sent) assertFalse(s.body.contains(SECRET), s.body);
    }

    @Test
    void theCapOf200FieldsIsOnlyForTheAppsFields() throws Exception {
        Client c = start(new FitaOptions().release("9.1"));
        assertTrue(c.ready(5000));
        c.identify("u_1", null);
        assertTrue(c.ready(5000));
        assertTrue(c.flag("new-checkout", false));
        c.screen("Cart");
        Map<String, Object> fields = new LinkedHashMap<>();
        fields.put("logger", "app");
        for (int i = 0; i < 250; i++) fields.put("a" + i, i);
        fields.put("level", "from the app");
        c.log("info", "the message", fields);
        assertTrue(c.flush(5000));
        Map<String, Object> log = net.items("/v1/logs").get(0);
        assertEquals("the message", log.get("message"));
        assertEquals("info", log.get("level"));
        assertEquals("9.1", log.get("release"));
        assertEquals("u_1", log.get("user_id"));
        assertEquals("on", log.get("flag.new-checkout"));
        assertEquals("app", log.get("logger"));
        for (String name : new String[] {"dt", "service", "env", "screen"}) assertNotNull(log.get(name), name);
        assertEquals(200 + 10, log.size());
        assertTrue(log.containsKey("a199") && !log.containsKey("a200"));
    }

    @Test
    void insideAFieldTheCapCountsEveryName() {
        Map<String, Object> inner = new LinkedHashMap<>();
        for (int i = 0; i < 250; i++) inner.put("a" + i, i);
        inner.put("message", "from the app");
        Map<String, Object> clean = Redact.redactItem("log", map("body", inner), Redact.Policy.defaults());
        assertEquals(200, ((Map<String, Object>) clean.get("body")).size());
    }

    @Test
    void anEndlessMapInAFieldStopsAtTheCap() {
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
