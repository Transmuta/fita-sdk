package sh.fita.tracing;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

import io.opentelemetry.api.trace.SpanKind;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;
import sh.fita.ContractFile;
import sh.fita.MainSecrets;

/** The values in the query of a database span never leave the app ({@code contract/driver_text.json}, {@code queries}). */
@SuppressWarnings("unchecked")
class QueryTextTest extends WithSink {

    /** With the main package's own answer about the secrets. */
    @Override
    Map<String, Object> fakeSink() {
        Map<String, Object> sink = super.fakeSink();
        sink.put("aroundSecrets", MainSecrets.around());
        return sink;
    }

    /** A main package from before the question: what may be a token goes whole. */
    @Test
    void withAnOlderMainPackage() {
        Mailbox.sink().set(super.fakeSink());
        assertEquals("select a from t where b = Bearer ? and c = ?", QueryText.hideValues("select a from t where b = Bearer 8S-4932-joRpTiLi and c = 7", "postgresql", ""));
        assertEquals("select first-name from t where token = ?", QueryText.hideValues("select first-name from t where token = 8S-4932-joRpTiLi", "postgresql", ""));
    }

    private static List<Map<String, Object>> cases(String list) throws Exception {
        return (List<Map<String, Object>>) ContractFile.read("driver_text.json").get(list);
    }

    private static String system(Map<String, Object> k) {
        return (String) k.getOrDefault("system", "");
    }

    private static String hide(Map<String, Object> k) {
        return QueryText.hideValues((String) k.get("input"), system(k), (String) k.getOrDefault("operation", ""));
    }

    @Test
    void queries() throws Exception {
        List<Map<String, Object>> cases = cases("queries");
        assertTrue(cases.size() >= 48);
        for (Map<String, Object> k : cases) {
            assertEquals(k.get("expected"), hide(k), (String) k.get("name"));
        }
    }

    @Test
    void names() throws Exception {
        List<Map<String, Object>> cases = cases("query_names");
        assertTrue(cases.size() >= 4);
        for (Map<String, Object> k : cases) {
            Map<String, Object> attributes = new HashMap<>(Map.of("db.system.name", k.get("system"), "db.statement", k.get("query")));
            assertEquals(k.get("expected"), QueryText.hideSpan((String) k.get("span"), attributes), (String) k.get("name"));
        }
    }

    @Test
    void spans() throws Exception {
        List<Map<String, Object>> cases = cases("query_spans");
        assertTrue(cases.size() >= 8);
        for (Map<String, Object> k : cases) {
            Map<String, Object> span = (Map<String, Object>) k.get("span");
            Map<String, Object> attributes = new HashMap<>((Map<String, Object>) span.get("attributes"));
            String name = QueryText.hideSpan((String) span.get("name"), attributes);
            assertEquals(k.get("expected"), Map.of("name", name, "attributes", attributes), (String) k.get("name"));
        }
    }

    @Test
    void theCommandsAreTheContracts() throws Exception {
        Map<String, Object> c = ContractFile.read("driver_text.json");
        assertEquals(new HashSet<>((List<String>) c.get("redis_commands")), Commands.REDIS);
        assertEquals(new HashSet<>((List<String>) c.get("redis_modules")), Commands.REDIS_MODULES);
        assertEquals(new HashSet<>((List<String>) c.get("mongodb_commands")), Commands.MONGODB);
        assertEquals(new HashSet<>((List<String>) c.get("mongodb_on_collection")), Commands.ON_COLLECTION);
    }

    @Test
    void cost() throws Exception {
        Growth growth = new Growth(ContractFile.read("driver_text.json"));
        for (Map<String, Object> k : cases("query_cost")) {
            assertEquals(Growth.join(k.get("expected")), QueryText.hideValues(Growth.join(k.get("input")), system(k), ""));
            growth.check((String) k.get("name"), k.get("input"), text -> QueryText.hideValues(text, system(k), ""));
        }
        for (String piece : new String[] {"q'[", "$a$", "\"a", "'\\", "-- ", "#", "/**/", "a:1", "\"a\" ", "1e", "E'", "x\n", "GET ?\n", " ", "🙂"}) {
            for (String system : new String[] {"", "mysql", "postgresql", "mongodb", "redis"}) growth.check(piece, text -> QueryText.hideValues(text, system, ""));
        }
    }

    /** What the cases of the contract do not say. */
    @Test
    void theEnds() {
        for (String[] k : new String[][] {
            {"postgresql", "select 1e+5, 1e, 0x1e-2, a.2fa, \"a\".5", "select ?, ?, ?-?, a.2fa, \"a\".5"},
            {"postgresql", "select 'a\\\\', $a b, $", "select ?, $a b, $"},
            {"", "select 'C:\\dir', 'ana'", "select ?, ?"},
            {"postgresql", "select /*/ 7", "select /*?"},
            {"postgresql", "select /* /* 7 */", "select /*?*/"},
            {"mysql", "select 1 --", "select ? -- ?"},
            {"mysql", "select `ana@example.com`, $$ana$$", "select ?, ?"},
            {"", "update or ignore `people` set name = \"ana\"", "update or ignore `people` set name = ?"},
            {"", "update people set name = \"ana\", x = `y`", "update people set name = \"ana\", x = `y`"},
            {"oracle", "select q'!ana", "select ?"},
            {"oracle", "select q'", "select ?"},
            {"mongodb", "{'a\\'b': -1.5, x: .5}", "{\"?\": \"?\", x: \"?\"}"},
            {"mongodb", "{\"\":1}", "{\"?\":\"?\"}"},
            {"redis", " get  a_b-c:7 x", "get a_b-c:?"},
            {"redis", "GET " + "a".repeat(40) + ":7", "GET " + "a".repeat(40) + ":?"},
            {"redis", "GET " + "a".repeat(41) + ":7", "GET ?"},
            {"redis", "a".repeat(31), "?"},
            {"redis", "", "?"},
            {"redis", "PING ", "PING"},
            {"postgresql", "select a from t where b = Bearer 8S-4932-joRpTiLi", "select a from t where b = Bearer [redacted]"},
            {"mysql", "select eyJhbGciOi-7-J9.eyJzdWIi-4932-OiJ1.c2ln-41-bmF0, 7", "select [redacted], ?"},
            {"postgresql", "select bearer authorization, 7", "select bearer authorization, ?"},
        }) {
            assertEquals(k[2], QueryText.hideValues(k[1], k[0], ""), k[1]);
        }
    }

    /** Through the processor, as an instrumentation would write them. */
    @Test
    void theSpanThatIsSent() {
        String query = "select\n'ana@example.com', 7 from `users`";
        provider.get("jdbc").spanBuilder("select\n'ana@example.com',").setSpanKind(SpanKind.CLIENT).setAttribute("db.system", "mysql")
                .setAttribute("db.statement", query).setAttribute("server.address", "db").startSpan().end();
        // past the cut of a long text, which would lose the quote that closes it
        provider.get("jdbc").spanBuilder("SELECT").setAttribute("db.query.text", "select '" + "ana ".repeat(20_000) + "', name").startSpan().end();
        // one that is not of a database keeps its name
        provider.get("jdbc").spanBuilder("say 'hi' 7").setAttribute("db.system", "mysql").startSpan().end();
        provider.forceFlush().join(5, java.util.concurrent.TimeUnit.SECONDS);
        Map<Object, Map<String, Object>> byName = new HashMap<>();
        for (Map<String, Object> span : allSpans()) byName.put(span.get("name"), attrs(span));
        assertEquals("select\n?, ? from `users`", byName.get("select\n?,").get("db.statement"));
        assertEquals("select ?, name", byName.get("SELECT").get("db.query.text"));
        assertTrue(byName.containsKey("say 'hi' 7"), byName.toString());
    }
}
