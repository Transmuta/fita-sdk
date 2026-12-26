package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.ByteArrayOutputStream;
import java.io.PrintStream;
import java.lang.reflect.Array;
import java.lang.reflect.Field;
import java.lang.reflect.Modifier;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Deque;
import java.util.HashMap;
import java.util.IdentityHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.atomic.AtomicReference;
import org.junit.jupiter.api.Test;

/**
 * The key does not show up when someone dumps an SDK object: neither in the {@code toString} (in a log, in a map,
 * in an exception's message) nor for whoever reads the fields by reflection (Gson, the
 * {@code ReflectionToStringBuilder}), which skips a {@code transient} field.
 */
class KeyDumpTest {
    static final String SECRET = "SECRET1234567890";
    static final String KEY = "fita_br_sec_" + SECRET;

    static List<String> leaks(Map<String, Object> roots) throws Exception {
        List<String> found = new ArrayList<>();
        Set<Object> seen = Collections.newSetFromMap(new IdentityHashMap<>());
        Deque<Object[]> todo = new ArrayDeque<>();
        roots.forEach((name, o) -> todo.add(new Object[] {name, o}));
        while (!todo.isEmpty()) {
            Object[] next = todo.poll();
            String path = (String) next[0];
            Object o = next[1];
            if (o == null || !seen.add(o)) continue;
            String text;
            try {
                text = o instanceof byte[] ? new String((byte[]) o, StandardCharsets.ISO_8859_1) : String.valueOf(o);
            } catch (RuntimeException e) {
                continue;
            }
            if (text.contains(SECRET)) found.add(path + " (" + o.getClass().getName() + ")");
            if (o instanceof Map) {
                ((Map<?, ?>) o).forEach((k, v) -> {
                    todo.add(new Object[] {path + ".key", k});
                    todo.add(new Object[] {path + "[" + k + "]", v});
                });
            } else if (o instanceof Iterable) {
                for (Object item : (Iterable<?>) o) todo.add(new Object[] {path + "[]", item});
            } else if (o instanceof Object[]) {
                for (int i = 0; i < Array.getLength(o); i++) todo.add(new Object[] {path + "[" + i + "]", Array.get(o, i)});
            } else if (o instanceof AtomicReference) {
                todo.add(new Object[] {path + ".get()", ((AtomicReference<?>) o).get()});
            }
            if (!o.getClass().getName().startsWith("sh.fita.")) continue;
            // the fields, including those captured by a lambda
            for (Class<?> k = o.getClass(); k != null && k != Object.class; k = k.getSuperclass()) {
                for (Field f : k.getDeclaredFields()) {
                    if (Modifier.isStatic(f.getModifiers()) || Modifier.isTransient(f.getModifiers())) continue;
                    try {
                        f.setAccessible(true);
                        todo.add(new Object[] {path + "." + f.getName(), f.get(o)});
                    } catch (RuntimeException e) {
                        // a field from another module
                    }
                }
            }
        }
        return found;
    }

    @Test
    void theKeyIsInNoTextAndInNoFieldThatADumpReads() throws Exception {
        try (FakeIngest ingest = new FakeIngest()) {
            ByteArrayOutputStream err = new ByteArrayOutputStream();
            Client client = new Client(new PrintStream(err, true, StandardCharsets.UTF_8), name -> null);
            FitaOptions options = new FitaOptions().key(KEY).host(ingest.url).service("shop").flushOnExit(false).captureUncaught(false);
            client.init(options);
            try {
                client.log("info", "the options: " + options, Map.of("options", options, "list", List.of(options)));
                client.captureError(new IllegalStateException("config: " + options), Map.of("options", options));
                client.metric("queue", 1, null, null, null);
                Map<String, Object> roots = new HashMap<>();
                roots.put("options", options);
                roots.put("client", client);
                client.withUser("u_1", null, () -> {
                    roots.put("user", client.people().copy());
                    roots.put("task", client.people().carry());
                    return null;
                });
                roots.put("rejected", Keys.parseKey("fita_br_api_" + SECRET));
                roots.put("malformed", Keys.parseKey(KEY + " with a space"));
                roots.put("bridge", Bridge.sinkBox());
                roots.put("handlers", java.util.logging.Logger.getLogger("").getHandlers());
                assertEquals(List.of(), leaks(roots));
                assertTrue(client.flush(3000));
            } finally {
                client.close(500);
            }
            for (FakeIngest.Received r : ingest.at("/v1/logs")) assertTrue(!r.body.contains(SECRET), r.body);
            for (FakeIngest.Received r : ingest.at("/api/1/envelope/")) assertTrue(!r.body.contains(SECRET), r.body);
            // and it gets where it has to
            assertEquals("Bearer " + KEY, ingest.at("/v1/logs").get(0).headers.get("authorization"));
            assertTrue(!err.toString(StandardCharsets.UTF_8).contains(SECRET));
        }
    }
}
