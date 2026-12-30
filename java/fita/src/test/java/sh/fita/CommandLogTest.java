package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import org.junit.jupiter.api.Test;

/** The commands MongoDB's drivers log ({@code contract/command_log.json}). */
@SuppressWarnings("unchecked")
class CommandLogTest {
    private static final Redact.Policy OPEN = new Redact.Policy(null, null, List.of(), false);
    private static final String LEAD = "commandName find requestId 7 command ";

    private static Map<String, Object> contract() throws Exception {
        return ContractTest.load("command_log.json");
    }

    private static String clean(String text) {
        return Redact.redactText(text, OPEN);
    }

    private static Object field(Object value) {
        return Redact.redactItem("log", fields("insert", 7, value), OPEN).get("command");
    }

    private static Map<String, Object> fields(Object name, Object request, Object command) {
        Map<String, Object> fields = new LinkedHashMap<>();
        fields.put("commandName", name);
        fields.put("requestId", request);
        fields.put("command", command);
        return fields;
    }

    @Test
    void texts() throws Exception {
        List<Map<String, Object>> cases = ContractTest.list(contract(), "texts");
        assertTrue(cases.size() >= 40);
        for (Map<String, Object> k : cases) {
            assertEquals(k.get("expected"), clean((String) k.get("input")), (String) k.get("name"));
            assertEquals(k.get("expected"), clean((String) k.get("expected")), "again: " + k.get("name"));
        }
    }

    @Test
    void items() throws Exception {
        List<Map<String, Object>> cases = ContractTest.list(contract(), "items");
        assertTrue(cases.size() >= 14);
        for (Map<String, Object> k : cases) {
            assertEquals(k.get("expected"), Redact.redactItem(k.get("type"), (Map<String, Object>) k.get("input"), OPEN), (String) k.get("name"));
            assertEquals(k.get("expected"), Redact.redactItem(k.get("type"), (Map<String, Object>) k.get("expected"), OPEN), "again: " + k.get("name"));
        }
    }

    @Test
    void aDocumentCutAnywhereGoesWhole() throws Exception {
        List<String> left = new ArrayList<>();
        for (Object document : (List<Object>) contract().get("cuts")) {
            String whole = (String) document;
            for (int size = 1; size < whole.length(); size++) {
                String cut = whole.substring(0, size) + "...";
                if (!"[redacted]".equals(field(cut))) left.add(cut);
                for (String text : new String[] {cut, Json.write(cut)}) {
                    if (!clean(LEAD + text + " serverPort 27017").equals(LEAD + "[redacted]")) left.add(text);
                }
            }
        }
        assertEquals(List.of(), left);
    }

    @Test
    void cost() throws Exception {
        Growth growth = new Growth(ContractTest.load("driver_text.json"));
        for (Map<String, Object> k : ContractTest.list(contract(), "cost")) {
            assertEquals(Growth.join(k.get("expected")), clean(Growth.join(k.get("input"))), (String) k.get("name"));
            growth.check((String) k.get("name"), k.get("input"), CommandLogTest::clean);
        }
    }

    @Test
    void theCommandsAreTheContracts() throws Exception {
        Map<String, Object> c = ContractTest.load("driver_text.json");
        Set<String> all = new HashSet<>(CommandDocument.ON_COLLECTION);
        all.addAll(CommandDocument.OTHERS);
        assertEquals(new HashSet<>((List<String>) c.get("mongodb_commands")), all);
        assertEquals(new HashSet<>((List<String>) c.get("mongodb_on_collection")), CommandDocument.ON_COLLECTION);
    }

    /** What the cases of the contract do not say. */
    @Test
    void theEnds() {
        for (String[] k : new String[][] {
            {"{\"a\":[-1.5,2e-7,3E5,0.1,true,null]}", "{\"a\":[\"?\",\"?\",\"?\",\"?\",true,null]}"},
            {"{\"find\":\"a@b\",\"x\":\"\"}", "{\"find\":\"?\",\"x\":\"?\"}"},
            {"{\"\":1,\"a b\":\"c\"}", "{\"?\":\"?\",\"a b\":\"?\"}"},
            {"{\"" + "a".repeat(301) + "\":1}", "{\"?\":\"?\"}"},
            {"{\"a\":\"\\x\"}", "{\"a\":\"?\"}"},
            {"{a:1}", "[redacted]"},
        }) {
            assertEquals(LEAD + k[1], clean(LEAD + k[0]), k[0]);
        }
        // a text of JSON inside another, with its letters written as numbers
        assertEquals(LEAD + "\"{\\\"a\\\":\\\"?\\\"}\"", clean(LEAD + "\"{\\u0022a\\\":\\\"b\\x41\\\"}\""));
        assertEquals(LEAD + "[redacted]", clean(LEAD + "\"{\\u00zza\\\":\\x4"));
        assertEquals(LEAD + "[redacted]", clean(LEAD + "\"{\\\"a\\\":\\u00zz\\x4\\\"}\""));
    }

    /** Only the two names together, the second with a whole number, say that it is this log. */
    @Test
    void whichFieldsAreTheLog() {
        String command = "{\"find\":\"people\",\"filter\":{\"name\":\"ana\"}}";
        String hidden = "{\"find\":\"people\",\"filter\":{\"name\":\"?\"}}";
        for (Object request : new Object[] {7, 7L, "-7", 7.0, new java.math.BigInteger("7")}) {
            assertEquals(hidden, Redact.redactItem("log", fields("find", request, command), OPEN).get("command"), String.valueOf(request));
        }
        for (Object request : new Object[] {null, "7a", 7.5, "", true, List.of(7)}) {
            assertEquals(command, Redact.redactItem("log", fields("find", request, command), OPEN).get("command"), String.valueOf(request));
        }
        assertEquals(command, Redact.redactItem("log", fields(7, 7, command), OPEN).get("command"));
    }

    @Test
    void whatIsLongerThanWhatGoesOutIsNotHalfRead() {
        String command = "{\"insert\":\"people\",\"documents\":[" + "7,".repeat(16_000) + "41771]}";
        String out = clean("commandName insert requestId 7 command " + command);
        assertFalse(out.contains("7,") || out.contains("41771"), out);
        assertEquals("[redacted]", field(command));
        // deeper than any that MongoDB takes
        assertEquals("[redacted]", field("{\"a\":".repeat(300) + "1" + "}".repeat(300)));
    }

    /** The other rules read the text too, which some of them give back without its colours, or without a line. */
    @Test
    void besideWhatTheOthersHide() {
        String command = "The request ID is 7 and the operation ID is 5. Command: ";
        for (String[] k : new String[][] {
            {"\u001b[1m(0.5ms)  select * from people where name = 'ana'\u001b[0m commandName find requestId 7 command {\"a\":\"bia\"}",
                "(0.5ms)  select * from people where name = '[redacted]' commandName find requestId [redacted] command {[redacted]}"},
            {"boom\n  Detail: Key (a)=(ana) already exists.\n  Hint: y\n" + command + "{\"a\":\"bia\"}", "boom\n  Hint: y\n" + command + "{\"a\":\"?\"}"},
            {"\u001b[1m(0.5ms)  select * from t where a = 'ana'\u001b[0m\nboom\n  Detail: Key (a)=(bia) already exists.\n  Hint: y",
                "(0.5ms)  select * from t where a = '[redacted]'\nboom\n  Hint: y"},
            {"Key (a)=(ana, " + command + "{\"c\":\"bia\"}, 7) already exists.", "Key (a)=([redacted]) already exists."},
            {command + "{\"a\":\"Key (b)=(ana\"} and Key (b)=(bia)", command + "{\"a\":\"?\"} and Key (b)=([redacted])"},
            {"save insert into t values ('ana', '" + command + "{') - duplicate", "save insert into t values ('[redacted]', '[redacted]"},
        }) {
            assertEquals(k[1], clean(k[0]), k[0]);
        }
    }

    /** Each colour that goes leaves a new one, and only the first time counts. */
    @Test
    void coloursInsideColours() {
        String nested = "QUERY OK db=0.5ms SELECT a FROM t WHERE b = 'ana' " + "\u001b".repeat(3000) + "[0m".repeat(3000);
        assertEquals("[redacted]", clean(nested + " Command started find shop {\"a\": \"bia\"}"));
    }

    /** The step of the trail, which is cut after it. */
    @Test
    void theStep() {
        Trail trail = new Trail();
        trail.log("debug", "commandName insert requestId 7 command {\"insert\":\"people\",\"documents\":[{\"name\":\"ana\"}],\"note\":\"" + "x".repeat(400) + "\"}",
                null, Redact.Policy.defaults());
        assertEquals("commandName insert requestId 7 command {\"insert\":\"people\",\"documents\":[{\"name\":\"?\"}],\"note\":\"?\"}", trail.values().get(0).get("message"));
    }
}
