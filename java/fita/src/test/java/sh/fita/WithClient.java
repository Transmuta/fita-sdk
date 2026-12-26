package sh.fita;

import java.io.ByteArrayOutputStream;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;

/** A client of its own for each test, against a fake ingest on the machine itself. */
abstract class WithClient {
    static final String KEY = "fita_br_sec_test1234567890";
    static final Map<String, Object> EVERYONE = Map.of("who", Map.of("kind", "everyone"), "percent", 100L, "split", Map.of("on", 100L));

    FakeIngest ingest;
    ByteArrayOutputStream err;
    Map<String, String> env;
    Client client;

    static Map<String, Object> toggle(String key, List<Object> rules, boolean on) {
        Map<String, Object> f = new LinkedHashMap<>();
        f.put("key", key);
        f.put("kind", "toggle");
        f.put("variants", List.of(Map.of("key", "off", "value", "false"), Map.of("key", "on", "value", "true")));
        f.put("fallback", "off");
        f.put("on", on);
        f.put("rules", rules);
        f.put("rest", "off");
        return f;
    }

    @BeforeEach
    void setUp() throws Exception {
        ingest = new FakeIngest();
        err = new ByteArrayOutputStream();
        env = new HashMap<>();
    }

    @AfterEach
    void tearDown() {
        if (client != null) client.close(500);
        ingest.close();
        Bridge.tracingBox().set(null);
    }

    Client start(FitaOptions o) {
        client = new Client(new PrintStream(err, true, StandardCharsets.UTF_8), env::get);
        client.init(o);
        return client;
    }

    FitaOptions options() {
        return new FitaOptions().key(KEY).host(ingest.url).julBridge(false).flushOnExit(false).captureUncaught(false).service("checkout").release("v1");
    }

    String warnings() {
        return err.toString(StandardCharsets.UTF_8);
    }
}
