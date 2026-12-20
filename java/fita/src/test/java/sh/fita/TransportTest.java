package sh.fita;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import java.net.ServerSocket;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.function.Function;
import org.junit.jupiter.api.Test;

/** The queue and the sending. */
class TransportTest {
    static byte[] b(String s) {
        return s.getBytes(StandardCharsets.UTF_8);
    }

    /** A fake sender that stores the batches and answers what the test says. */
    static final class Sender implements Function<List<byte[]>, Transport.Result> {
        final List<List<String>> batches = Collections.synchronizedList(new ArrayList<>());
        final List<Long> times = Collections.synchronizedList(new ArrayList<>());
        volatile Transport.Result next = Transport.SENT;

        @Override
        public Transport.Result apply(List<byte[]> items) {
            List<String> batch = new ArrayList<>();
            for (byte[] i : items) batch.add(new String(i, StandardCharsets.UTF_8));
            batches.add(batch);
            times.add(System.nanoTime());
            return next;
        }
    }

    final List<String> refused = Collections.synchronizedList(new ArrayList<>());
    final List<Integer> dropped = Collections.synchronizedList(new ArrayList<>());

    Lane lane(Sender s, int maxItems, int maxBytes, long maxBuffer, double interval) {
        return new Lane("test", maxItems, maxBytes, maxBuffer, interval, s, (st, code) -> refused.add(st + " " + code), dropped::add);
    }

    /** Sends what there is and waits up to {@code timeoutNanos}. {@code true} if the queue emptied. */
    static boolean flush(Lane l, long timeoutNanos) {
        return l.await(l.requestFlush(), System.nanoTime() + timeoutNanos);
    }

    @Test
    void joinsUpToTheItemLimitAndSendsTheRestRightAfter() {
        Sender s = new Sender();
        Lane l = lane(s, 3, 1 << 20, 1 << 20, 10.0);
        for (int i = 0; i < 7; i++) l.push(b("i" + i), 1);
        assertTrue(flush(l, 3_000_000_000L));
        assertEquals(List.of(List.of("i0", "i1", "i2"), List.of("i3", "i4", "i5"), List.of("i6")), s.batches);
    }

    @Test
    void waitsTheIntervalBeforeSendingLittle() throws Exception {
        Sender s = new Sender();
        Lane l = lane(s, 500, 1 << 20, 1 << 20, 0.3);
        long t = System.nanoTime();
        l.push(b("a"), 1);
        Thread.sleep(100);
        assertTrue(s.batches.isEmpty());
        long deadline = System.currentTimeMillis() + 3000;
        while (s.batches.isEmpty() && System.currentTimeMillis() < deadline) Thread.sleep(10);
        assertEquals(1, s.batches.size());
        assertTrue(s.times.get(0) - t >= 250_000_000L);
    }

    @Test
    void theByteLimitSplitsTheBatch() {
        Sender s = new Sender();
        Lane l = lane(s, 500, 10, 1 << 20, 10.0);
        l.push(b("aaaaaa"), 1);
        l.push(b("bbbbbb"), 1);
        assertTrue(flush(l, 3_000_000_000L));
        assertEquals(List.of(List.of("aaaaaa"), List.of("bbbbbb")), s.batches);
    }

    @Test
    void withoutConnectionKeepsAndRetriesWithGrowingWait() throws Exception {
        Sender s = new Sender();
        s.next = Transport.RETRY;
        Lane l = lane(s, 500, 1 << 20, 1 << 20, 0.0);
        l.push(b("a"), 1);
        Thread.sleep(3500); // 0 s, 1 s, 2 s (3 s), and the next one only at 7 s
        assertEquals(3, s.batches.size(), s.times.toString());
        long first = s.times.get(1) - s.times.get(0);
        long second = s.times.get(2) - s.times.get(1);
        assertTrue(first >= 900_000_000L && second >= 1_900_000_000L, first + " " + second);
        s.next = Transport.SENT;
        assertTrue(flush(l, 2_000_000_000L)); // flush does not wait for the backoff
        assertEquals(0, l.size());
    }

    @Test
    void respectsRetryAfter() throws Exception {
        Sender s = new Sender();
        s.next = new Transport.Result(false, true, 0.2, 429, "");
        Lane l = lane(s, 500, 1 << 20, 1 << 20, 0.0);
        l.push(b("a"), 1);
        Thread.sleep(700);
        assertTrue(s.batches.size() >= 3, "attempts: " + s.batches.size());
    }

    @Test
    void aRefusalWarnsAndDropsWithoutRepeating() throws Exception {
        Sender s = new Sender();
        s.next = new Transport.Result(false, false, -1, 403, "plan");
        Lane l = lane(s, 500, 1 << 20, 1 << 20, 0.0);
        l.push(b("a"), 1);
        assertTrue(flush(l, 2_000_000_000L));
        Thread.sleep(200);
        assertEquals(1, s.batches.size());
        assertEquals(List.of("403 plan"), refused);
    }

    @Test
    void fullDropsTheLowestPriorityFirstAndTheErrorStays() {
        Sender s = new Sender();
        s.next = Transport.RETRY;
        Lane l = lane(s, 500, 1 << 20, 100, 100.0);
        for (int i = 0; i < 5; i++) l.push(b("d-" + "x".repeat(10)), 0);
        for (int i = 0; i < 3; i++) l.push(b("e-" + "x".repeat(10)), 3);
        for (int i = 0; i < 3; i++) l.push(b("i-" + "x".repeat(10)), 1);
        s.next = Transport.SENT;
        assertTrue(flush(l, 3_000_000_000L));
        List<String> all = new ArrayList<>();
        for (List<String> batch : s.batches) all.addAll(batch);
        long errors = all.stream().filter(x -> x.startsWith("e-")).count();
        assertEquals(3, errors);
        assertFalse(dropped.isEmpty());
    }

    @Test
    void flushGivesUpOnTimeWithoutHanging() {
        Sender s = new Sender();
        s.next = Transport.RETRY;
        Lane l = lane(s, 500, 1 << 20, 1 << 20, 0.0);
        l.push(b("a"), 1);
        long t = System.nanoTime();
        assertFalse(flush(l, 300_000_000L));
        assertTrue(System.nanoTime() - t < 1_500_000_000L);
    }

    @Test
    void afterClosingItTakesNothingMore() {
        Sender s = new Sender();
        Lane l = lane(s, 500, 1 << 20, 1 << 20, 0.0);
        l.close();
        l.push(b("a"), 1);
        assertEquals(0, l.size());
    }

    @Test
    void theThreadIsADaemonWithoutTheAppClassLoaderNorItsThreadLocals() throws Exception {
        InheritableThreadLocal<String> mdc = new InheritableThreadLocal<>();
        mdc.set("from the app");
        List<Object> seen = Collections.synchronizedList(new ArrayList<>());
        Lane l = new Lane("daemon", 500, 1 << 20, 1 << 20, 0.0, items -> {
            Thread t = Thread.currentThread();
            seen.add(t.isDaemon());
            seen.add(t.getContextClassLoader());
            seen.add(mdc.get());
            seen.add(t.getName());
            return Transport.SENT;
        }, (a, c) -> {}, n -> {});
        l.push(b("a"), 1);
        assertTrue(flush(l, 2_000_000_000L));
        assertEquals(List.of(true, "null", "null", "fita-daemon"),
                List.of(seen.get(0), String.valueOf(seen.get(1)), String.valueOf(seen.get(2)), seen.get(3)));
    }

    // With no memory for a thread, Lane.requestFlush says there is nobody to send, and whoever waits sends on its own.
    @Test
    void withoutAThreadTheOneWhoWaitsSendsByItself() {
        Sender s = new Sender();
        Lane l = lane(s, 2, 1 << 20, 1 << 20, 60.0);
        l.push(b("i0"), 1);
        assertTrue(l.await(false, System.nanoTime() + 3_000_000_000L));
        assertEquals(List.of(List.of("i0")), s.batches);
        assertEquals(0, l.size());
        s.next = Transport.RETRY;
        l.push(b("i1"), 1);
        assertFalse(l.await(false, System.nanoTime() + 3_000_000_000L), "without a connection, it returns right away, with the item in the queue");
        assertEquals(1, l.size());
        assertFalse(l.await(false, System.nanoTime() - 1), "with no time left, it does not even try");
        assertEquals(2, s.batches.size());
    }

    @Test
    void theInterruptedWaitGivesUpAndGivesTheInterruptionBack() {
        Sender s = new Sender();
        s.next = Transport.RETRY;
        Lane l = lane(s, 500, 1 << 20, 1 << 20, 60.0);
        l.push(b("a"), 1);
        Thread.currentThread().interrupt();
        assertFalse(l.await(true, System.nanoTime() + 3_000_000_000L));
        assertTrue(Thread.interrupted());
    }

    @Test
    void aDefectInTheSenderOrInTheWarningsDoesNotLoseTheQueue() {
        List<Integer> calls = Collections.synchronizedList(new ArrayList<>());
        Lane l = new Lane("defect", 500, 1 << 20, 10, 0.0, items -> {
            calls.add(items.size());
            if (calls.size() == 1) throw new IllegalStateException("defect in the sending");
            if (calls.size() == 2) return null;
            return new Transport.Result(false, false, -1, 400, "x");
        }, (status, code) -> {
            throw new IllegalStateException("defect in the warning");
        }, n -> {
            throw new IllegalStateException("defect in the warning");
        });
        l.push(b("aaaa"), 1);
        assertFalse(flush(l, 100_000_000L));
        assertFalse(flush(l, 100_000_000L), "a defect and a null count as a network failure: it tries again");
        assertTrue(flush(l, 3_000_000_000L), "rejected: throws it away and carries on");
        for (int i = 0; i < 5; i++) l.push(b("cccc"), 0); // it goes past the cap, and the warning throws
        assertTrue(flush(l, 3_000_000_000L));
    }

    // ----- the real sending, against the fake ingest -----

    @Test
    void the202IsSuccessAndTheBigBodyGoesInGzip() throws Exception {
        try (FakeIngest ingest = new FakeIngest()) {
            Transport t = new Transport();
            String big = "[\"" + "x".repeat(5000) + "\"]";
            Transport.Result r = t.send(ingest.url + "/v1/logs", Map.of("content-type", "application/json"), b(big));
            assertTrue(r.ok);
            FakeIngest.Received got = ingest.waitFor("/v1/logs").get(0);
            assertEquals("gzip", got.headers.get("content-encoding"));
            assertEquals(big, got.body);
            t.send(ingest.url + "/v1/logs", Map.of(), b("[]"));
            assertEquals(null, ingest.waitFor("/v1/logs", 2, 3000).get(1).headers.get("content-encoding"));
        }
    }

    @Test
    void redirectIsRefusedAndNotFollowed() throws Exception {
        try (FakeIngest ingest = new FakeIngest()) {
            ingest.status.put("/v1/logs", 302);
            ingest.headers.put("/v1/logs", Map.of("location", ingest.url + "/other"));
            Transport.Result r = new Transport().send(ingest.url + "/v1/logs", Map.of(), b("[]"));
            assertFalse(r.ok);
            assertFalse(r.retry);
            assertEquals("redirect", r.code);
            assertTrue(ingest.at("/other").isEmpty());
        }
    }

    @Test
    void retriesOn429And503WithRetryAfterAndBringsTheRefusalCodeOn4xx() throws Exception {
        try (FakeIngest ingest = new FakeIngest()) {
            Transport t = new Transport();
            ingest.status.put("/a", 429);
            ingest.headers.put("/a", Map.of("retry-after", "7"));
            Transport.Result r = t.send(ingest.url + "/a", Map.of(), b("[]"));
            assertTrue(r.retry);
            assertEquals(7.0, r.retryAfter);
            ingest.status.put("/b", 503);
            assertTrue(t.send(ingest.url + "/b", Map.of(), b("[]")).retry);
            ingest.status.put("/c", 501);
            assertFalse(t.send(ingest.url + "/c", Map.of(), b("[]")).retry);
            ingest.status.put("/d", 400);
            Transport.Result d = t.send(ingest.url + "/d", Map.of(), b("[]"));
            assertFalse(d.retry);
            assertEquals("forced", d.code);
            ingest.forced = "<html>" + "x".repeat(5000);
            assertEquals("http_400", t.send(ingest.url + "/d", Map.of(), b("[]")).code, "a body that is not Fita's");
            ingest.forced = "{\"error\":{\"code\":\"" + "x".repeat(100) + "\"}}";
            assertEquals(64, t.send(ingest.url + "/d", Map.of(), b("[]")).code.length());
        }
    }

    @Test
    void networkDownRetries() throws Exception {
        int port;
        try (ServerSocket s = new ServerSocket(0)) {
            port = s.getLocalPort();
        }
        Transport.Result r = new Transport().send("http://127.0.0.1:" + port + "/v1/logs", Map.of(), b("[]"));
        assertFalse(r.ok);
        assertTrue(r.retry);
    }

    @Test
    void retryAfterReadsSecondsAndDatesWithACeiling() {
        assertEquals(3.0, Transport.retryAfter("3"));
        assertEquals(300.0, Transport.retryAfter("99999"));
        assertEquals(-1.0, Transport.retryAfter("abc"));
        assertEquals(-1.0, Transport.retryAfter("-5"));
        assertEquals(-1.0, Transport.retryAfter(null));
        assertEquals(-1.0, Transport.retryAfter("Wed, 21 Oct 2015 07:28:00 GMT"));
        assertEquals(300.0, Transport.retryAfter("Wed, 21 Oct 2065 07:28:00 GMT"));
        assertEquals(-1.0, Transport.retryAfter("NaN"));
    }

    @Test
    void theWaitDoublesUpToFiveMinutes() {
        List<Double> waits = new ArrayList<>();
        double last = 0;
        for (int i = 0; i < 11; i++) waits.add(last = Transport.nextBackoff(last));
        assertEquals(List.of(1.0, 2.0, 4.0, 8.0, 16.0, 32.0, 64.0, 128.0, 256.0, 300.0, 300.0), waits);
    }

    @Test
    void theInterruptedSendIsARetryAndTheInterruptionComesBack() throws Exception {
        try (FakeIngest ingest = new FakeIngest()) {
            ingest.delayMs = 3000;
            Thread.currentThread().interrupt();
            assertTrue(new Transport().send(ingest.url + "/a", Map.of(), b("[]")).retry);
            assertTrue(Thread.interrupted());
        }
    }
}
