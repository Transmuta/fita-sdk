package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertSame;
import static org.junit.jupiter.api.Assertions.assertThrows;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.io.IOException;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CompletableFuture;
import java.util.function.Supplier;
import org.junit.jupiter.api.Test;

/** The API the app sees, all of it: each method of {@link Fita} and {@link FitaLambda} with a real client behind. */
@SuppressWarnings("unchecked")
class FitaTest {
    @Test
    void everyPublicMethodDoesWhatItSays() throws Exception {
        try (FakeIngest ingest = new FakeIngest()) {
            Fita.init(new FitaOptions().key(WithClient.KEY).host(ingest.url).julBridge(false).flushOnExit(false).captureUncaught(false)
                    .service("shop").release("v1").logLevel("debug"));
            try {
                calls();
                boolean soon = Fita.flush(); // up to 2 s: on a busy machine, what is missing goes in the next one
                assertTrue(soon || Fita.flush(Duration.ofSeconds(10)));
                sent(ingest);
            } finally {
                assertTrue(Fita.close(Duration.ofSeconds(10)));
            }
        }
        Fita.info("after close, nothing breaks");
        assertEquals("kept", Fita.withFields(Map.of("a", 1), () -> "kept"));
    }

    private static void calls() throws Exception {
        IllegalStateException boom = new IllegalStateException("boom");
        Fita.debug("d1");
        Fita.debug("d2", Map.of("n", 1));
        Fita.debug("d3", boom);
        Fita.info("i1");
        Fita.info("i2", Map.of("n", 1));
        Fita.info("i3", boom);
        Fita.warn("w1");
        Fita.warn("w2", boom);
        Fita.error("e1");
        Fita.error("e2", boom);
        Fita.error("e3", (Throwable) null);
        List<String> ran = new ArrayList<>();
        Fita.withUser("u1", () -> Fita.withFields(Map.of("order", 7), () -> {
            Fita.span("s1", () -> {
                ran.add("runnable");
            });
            Fita.span("s2", Map.of("n", 1), () -> {
                Fita.info("inside");
            });
        }));
        assertEquals(1, ran.size());
        assertEquals(3, Fita.withUser("u1", Map.of("email", "ana@example.com"), () -> Fita.span("s", () -> 3)));
        assertEquals(4, Fita.withFields(Map.of("a", 1), () -> Fita.span("s", Map.of("n", 1), () -> 4)));
        Fita.withUser("u2", Map.of("email", "bia@example.com"), () -> {
            Fita.captureError(boom);
            Fita.track("opened");
        });
        Fita.withUser("u2", Map.of(), (Runnable) null);
        Fita.withFields(Map.of(), (Runnable) null);
        assertNull(Fita.withFields(Map.of(), (Supplier<Object>) null));
        Fita.span("s", (Runnable) null);
        Fita.heartbeat("plain");
        Fita.heartbeat("late", HeartbeatStatus.ERROR);
        Fita.heartbeat("took", HeartbeatStatus.OK, Duration.ofMillis(1500));
        Fita.withHeartbeat("task", () -> {
            ran.add("job");
        });
        Fita.withHeartbeat("none", (Runnable) null);
        assertEquals("x", Fita.withHeartbeat("value", () -> CompletableFuture.completedFuture("x")).join());
        assertEquals(Map.of(), Fita.getAllFlags());
        assertEquals(Map.of(), Fita.getBrowserFlags());
        assertEquals("\"\\u003c/script>\"", Fita.toHtmlJson("</script>").replace("\\u003e", ">"));
        // what the app throws comes out as it came, checked or not
        IOException checked = new IOException("disk");
        assertSame(checked, assertThrows(IOException.class, () -> FitaLambda.handle(() -> {
            throw checked;
        })));
        assertEquals("answer", FitaLambda.handle(() -> "answer"));
        FitaLambda.handle(() -> {
            ran.add("handler");
        });
        assertEquals(List.of("runnable", "job", "handler"), ran);
    }

    private static void sent(FakeIngest ingest) throws Exception {
        List<String> logs = new ArrayList<>();
        for (Map<String, Object> l : ingest.items("/v1/logs")) {
            logs.add(l.get("level") + " " + l.get("message") + (l.get("error") instanceof Map ? " +error" : "") + (l.containsKey("order") ? " " + l.get("order") : ""));
        }
        assertEquals(List.of("debug d1", "debug d2", "debug d3 +error", "info i1", "info i2", "info i3 +error", "warn w1", "warn w2 +error",
                "error e1", "error e2 +error", "error e3", "info inside 7"), logs);
        List<String> beats = new ArrayList<>();
        List<Object> users = new ArrayList<>();
        for (Map<String, Object> e : ingest.errors()) {
            if (e.containsKey("monitor_slug")) beats.add(e.get("monitor_slug") + " " + e.get("status"));
            else users.add(e.get("user"));
        }
        java.util.Collections.sort(beats);
        assertEquals(List.of("late error", "plain ok", "task ok", "took ok", "value ok"), beats);
        assertEquals(2, users.size());
        assertTrue(users.contains(Map.of("id", "u2", "email", "bia@example.com")));
    }
}
