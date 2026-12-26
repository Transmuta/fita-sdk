package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.ByteArrayOutputStream;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

/** The flag rules over the network: what happens to them when Fita rejects, breaks or when the SDK closes. */
class FlagsDeliveryTest {
    static final Map<String, Object> VIP =
            Map.of("who", Map.of("kind", "cohort", "value", "vip"), "percent", 100L, "split", Map.of("off", 100L));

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

    Client start() {
        client = new Client(new PrintStream(err, true, StandardCharsets.UTF_8), name -> null);
        client.init(new FitaOptions().key(ClientTest.KEY).host(ingest.url).julBridge(false).flushOnExit(false).captureUncaught(false)
                .metrics(false).flagsInterval(Duration.ofMillis(100)));
        return client;
    }

    @Test
    void afterCloseTheFlagsDecideWithTheLastRulesTheCohortOnesToo() throws Exception {
        Map<String, Object> vip = ClientTest.toggle("vip", List.of(VIP), true);
        vip.put("rest", "on"); // whoever is not in the cohort gets it on
        ingest.rules = List.of(ClientTest.toggle("new-flow", List.of(ClientTest.EVERYONE), true), vip);
        ingest.cohortBody = "{\"flags\":{\"vip\":{\"variant\":\"off\",\"value\":\"false\"}}}";
        Client c = start();
        assertTrue(c.ready(5000));
        c.withUser("u_vip", null, () -> c.flag("vip", true));
        ingest.waitFor("/v1/flags");
        long deadline = System.currentTimeMillis() + 3000;
        while (c.withUser("u_vip", null, () -> c.flag("vip", true)) && System.currentTimeMillis() < deadline) Thread.sleep(10);
        c.close(1000);
        int asked = ingest.at("/v1/flags").size();
        assertTrue(c.flag("new-flow", false));
        assertFalse(c.withUser("u_vip", null, () -> c.flag("vip", true)), "the cohort the api already gave");
        assertTrue(c.withUser("u_other", null, () -> c.flag("vip", false)), "without an answer, it decides without the cohort, and not by the fallback");
        assertEquals("on", c.withUser("u_other", null, () -> c.variant("vip", "x")));
        assertTrue(c.ready(0), "the rules are still here");
        Thread.sleep(100);
        assertEquals(asked, ingest.at("/v1/flags").size(), "after close, it asks nothing else");
    }

    @Test
    void theRefusedKeyWarnsAndDoesNotAskAgainSoon() throws Exception {
        ingest.status.put("/v1/flags/rules", 401);
        Client c = start();
        ingest.waitFor("/v1/flags/rules");
        Thread.sleep(400);
        assertEquals(1, ingest.at("/v1/flags/rules").size());
        assertTrue(err.toString(StandardCharsets.UTF_8).contains("flags: the key was rejected"));
        assertFalse(c.ready(10));
        assertTrue(c.flag("new-flow", true));
    }

    @Test
    void theRulesThatBreakLaterDoNotEraseTheOnesInMemory() throws Exception {
        ingest.rules = List.of(ClientTest.toggle("new-flow", List.of(ClientTest.EVERYONE), true), "not a flag");
        Client c = start();
        assertTrue(c.ready(5000));
        ingest.status.put("/v1/flags/rules", 500);
        int before = ingest.at("/v1/flags/rules").size();
        ingest.waitFor("/v1/flags/rules", before + 1, 5000);
        Thread.sleep(100);
        assertTrue(c.flag("new-flow", false));
    }

    @Test
    void readyReturnsWhenTheAppInterruptsTheThread() {
        ingest.delayMs = 2000;
        Client c = start();
        Thread.currentThread().interrupt();
        assertFalse(c.ready(5000));
        assertTrue(Thread.interrupted(), "the interruption goes back to the app");
        c.close(10);
        assertFalse(c.ready(5000), "closed without the rules, it does not wait for them");
    }

    @Test
    void theAnswerOfTheCohortNeedsTheShapeOfTheApi() throws Exception {
        ingest.rules = List.of(ClientTest.toggle("vip", List.of(VIP), true));
        for (String body : new String[] {"{\"flags\":{\"vip\":\"on\"}}", "{\"flags\":[1]}", "[]", "{\"flags\":{\"vip\":{\"variant\":1}}}"}) {
            ingest.cohortBody = body;
            Client c = start();
            assertTrue(c.ready(5000));
            int before = ingest.at("/v1/flags").size();
            c.withUser("u_1", null, () -> c.flag("vip", true));
            ingest.waitFor("/v1/flags", before + 1, 5000);
            Thread.sleep(100);
            assertFalse(c.withUser("u_1", null, () -> c.flag("vip", true)), body);
            c.close(100);
        }
    }

    @Test
    void aBodyTooBigOrWithoutThe2xxIsAnError() {
        assertThrows(IllegalStateException.class, () -> new Transport.Response(200, null, null).flags(10, 10));
        assertThrows(IllegalStateException.class, () -> new Transport.Response(500, null, new byte[0]).flags(10, 10));
    }
}
