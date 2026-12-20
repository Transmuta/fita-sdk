package sh.fita.android;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Paths;
import java.util.List;
import java.util.Map;
import java.util.regex.Pattern;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

/** The contract shared by every SDK, read from the files in {@code contract/}, and not from a copy. */
class ContractTest {
    @Test
    void contract() throws Exception {
        String dir = System.getProperty("fita.contract", "../../contract");
        Contract.Result r = Contract.check(name -> Files.readAllBytes(Paths.get(dir, name)));
        assertEquals("", String.join("\n", r.failures));
        assertTrue(r.cases > 100, "cases: " + r.cases);
    }

    @Test
    @SuppressWarnings("unchecked")
    void aBrokenEmojiLosesNeitherTheBatchNorTheError(@TempDir File tmp) throws Exception {
        Fakes.FakeTransport net = new Fakes.FakeTransport();
        Client c = new Client(new Fakes.FakePlatform(tmp), net);
        c.init(new FitaOptions().key("fita_br_pub_test1234567890").host("http://127.0.0.1:9").service("shop \ud83d"));
        c.log("info", "good", null);
        c.log("info", "hi \ud83d", null);
        c.captureError(new RuntimeException("down \ude00"), null);
        assertTrue(c.flush(5000));
        c.close(1000);
        for (Fakes.Sent s : net.sent) {
            assertFalse(Pattern.compile("\\\\u[dD][89a-fA-F]").matcher(s.body).find(), s.body);
        }
        List<Map<String, Object>> logs = net.items("/v1/logs");
        assertEquals("good", logs.get(0).get("message"));
        assertEquals("hi \ufffd", logs.get(1).get("message"));
        assertEquals("shop \ufffd", logs.get(1).get("service"));
        // the envelope's length is counted after the fix
        String[] lines = net.to("/api/1/envelope/").get(0).body.split("\n", -1);
        long length = ((Number) ((Map<String, Object>) Json.parse(lines[1], 8)).get("length")).longValue();
        assertEquals(lines[2].getBytes(StandardCharsets.UTF_8).length, length);
        assertTrue(lines[2].contains("down \ufffd"), lines[2]);
    }
}
