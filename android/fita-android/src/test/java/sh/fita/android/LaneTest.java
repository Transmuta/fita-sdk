package sh.fita.android;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNotNull;
import static org.junit.jupiter.api.Assertions.assertTrue;
import static sh.fita.android.Fakes.eventually;

import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashSet;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.Semaphore;
import java.util.concurrent.atomic.AtomicInteger;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

/**
 * A queue on its own: when it batches, what it throws away, what it repeats, and how it carries on after a
 * failure of its own.
 */
class LaneTest {
    private static final int MB = 1024 * 1024;

    @TempDir File tmp;
    final List<String> sent = Collections.synchronizedList(new ArrayList<>());
    final List<String> refused = Collections.synchronizedList(new ArrayList<>());
    final AtomicInteger dropped = new AtomicInteger();
    final Device device = new Device(new Fakes.FakePlatform(null));
    volatile Transport.Result result = Transport.SENT;
    Lane lane;

    @AfterEach
    void close() {
        if (lane != null) lane.close();
    }

    Lane lane(File dir, Lane.Limits limits, Lane.Joiner joiner) {
        lane = new Lane("test", new LaneDir(dir), limits, joiner, body -> {
            sent.add(text(body));
            return result;
        }, new Lane.Watcher() {
            @Override
            public void refused(int status, String code) {
                refused.add(status + " " + code);
            }

            @Override
            public void dropped(int count) {
                dropped.addAndGet(count);
            }
        }, device);
        return lane;
    }

    Lane lane(File dir) {
        // an interval the test does not reach: the limit, or the flush, is what decides
        return lane(dir, new Lane.Limits(3, MB, MB, MB, 60_000, 1), LaneTest::comma);
    }

    @Test
    void clearedNothingIsLeftNorComesBack() throws Exception {
        File dir = new File(tmp, "spans");
        result = Transport.RETRY;
        Lane offline = lane(dir);
        offline.start();
        offline.push(bytes("a"), 1);
        assertFalse(offline.flush(Clock.after(200)));
        offline.push(bytes("b"), 1);
        offline.clear();
        assertEquals(0, dir.list().length);
        assertTrue(offline.flush(Clock.after(1000)), "there is nothing to wait for");
        result = Transport.SENT;
        sent.clear();
        offline.push(bytes("c"), 1);
        assertTrue(offline.flush(Clock.after(3000)));
        assertEquals(List.of("c"), sent);
    }

    @Test
    void whatWasBeingWrittenWhenItWasClearedDoesNotStay() throws Exception {
        File dir = new File(tmp, "spans");
        CountDownLatch writing = new CountDownLatch(1);
        CountDownLatch cleared = new CountDownLatch(1);
        Lane slow = lane(dir, new Lane.Limits(1, MB, MB, MB, 60_000, 1), items -> {
            writing.countDown();
            try {
                cleared.await();
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
            return comma(items);
        });
        slow.start();
        slow.push(bytes("a"), 1);
        writing.await();
        slow.clear();
        cleared.countDown();
        assertTrue(slow.flush(Clock.after(3000)));
        assertEquals(List.of(), sent);
        assertEquals(0, dir.list().length);
    }

    static void sleep(long ms) {
        try {
            Thread.sleep(ms);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
    }

    static byte[] comma(List<byte[]> items) {
        StringBuilder sb = new StringBuilder();
        for (byte[] i : items) sb.append(sb.length() > 0 ? "," : "").append(text(i));
        return bytes(sb.toString());
    }

    static byte[] bytes(String s) {
        return s.getBytes(StandardCharsets.UTF_8);
    }

    static String text(byte[] b) {
        return new String(b, StandardCharsets.UTF_8);
    }

    static boolean flush(Lane lane, long ms) {
        return lane.flush(Clock.after(ms));
    }

    @Test
    void aFullBatchLeavesWithoutWaitingForTheInterval() throws Exception {
        Lane l = lane(new File(tmp, "queue"));
        for (String s : new String[] {"a", "b", "c"}) l.push(bytes(s), 1);
        assertTrue(eventually(() -> sent.contains("a,b,c")), sent.toString());
    }

    @Test
    void theBatchRespectsTheCapOnItemsAndOnBytes() throws Exception {
        Lane l = lane(new File(tmp, "queue"), new Lane.Limits(2, 10, MB, MB, 60_000, 1), LaneTest::comma);
        result = Transport.RETRY;
        for (String s : new String[] {"1", "2", "3", "0123456789abc", "4"}) l.push(bytes(s), 1);
        l.persistNow();
        result = Transport.SENT;
        assertTrue(flush(l, 3000));
        // the item larger than the cap goes alone, and does not get stuck
        for (String batch : new String[] {"1,2", "3", "0123456789abc", "4"}) assertTrue(sent.contains(batch), sent.toString());
    }

    @Test
    void fullMemoryThrowsAwayTheLowestLevelFirst() {
        // without the thread, everything stays in memory: the queue only starts on the first push, and nothing
        // is delivered
        Lane l = lane(null, new Lane.Limits(1000, MB, 100, MB, 60_000, 1), LaneTest::comma);
        l.push(bytes("e".repeat(30)), 3);
        for (int i = 0; i < 3; i++) l.push(bytes(i + "d".repeat(29)), 0);
        // past 100: the oldest debug ones go, down to 90
        assertEquals(1, dropped.get());
        l.push(bytes("i".repeat(30)), 1);
        assertEquals(2, dropped.get());
        assertTrue(flush(l, 3000));
        String all = String.join(",", sent);
        assertTrue(all.contains("eeee") && all.contains("iiii") && all.contains("2dddd"), all);
        assertFalse(all.contains("0dddd") || all.contains("1dddd"), all);
    }

    @Test
    void aRejectionWarnsAndIsNotRepeatedAndAFailureIs() throws Exception {
        Lane l = lane(new File(tmp, "queue"));
        result = new Transport.Result(false, false, -1, 401, "invalid_key");
        l.push(bytes("rejected"), 1);
        assertTrue(flush(l, 3000));
        assertEquals(List.of("401 invalid_key"), refused);
        assertEquals(0, new File(tmp, "queue").list().length);

        result = new Transport.Result(false, true, 0.05, 503, "");
        l.push(bytes("again"), 1);
        assertFalse(flush(l, 200));
        result = Transport.SENT;
        assertTrue(flush(l, 3000));
        assertTrue(Collections.frequency(sent, "again") >= 2, sent.toString());
        assertEquals(1, refused.size());
    }

    @Test
    void ifItCannotBeSavedTheBatchLeavesFromMemory() throws Exception {
        File notADir = new File(tmp, "file");
        Files.write(notADir.toPath(), bytes("x"));
        Lane l = lane(notADir);
        l.push(bytes("in memory"), 2);
        l.persistNow();
        assertTrue(flush(l, 3000));
        assertEquals(List.of("in memory"), sent);
    }

    @Test
    void aFailureInsideTheQueueOnlyLosesTheCurrentBatch() throws Exception {
        AtomicInteger calls = new AtomicInteger();
        Lane l = lane(new File(tmp, "queue"), new Lane.Limits(1, MB, MB, MB, 0, 1), items -> {
            if (calls.incrementAndGet() == 1) throw new OutOfMemoryError("fake");
            return comma(items);
        });
        l.push(bytes("lost"), 1);
        assertTrue(eventually(() -> calls.get() == 1));
        l.push(bytes("after"), 1);
        assertTrue(flush(l, 3000), "the queue carries on, and does not wait forever for the batch that failed");
        assertEquals(List.of("after"), sent);
    }

    @Test
    void anErrorInAnSdkThreadDoesNotCloseTheApp() throws Exception {
        Thread.UncaughtExceptionHandler before = Thread.getDefaultUncaughtExceptionHandler();
        List<Throwable> escaped = Collections.synchronizedList(new ArrayList<>());
        Thread.setDefaultUncaughtExceptionHandler((t, e) -> escaped.add(e));
        try {
            Thread t = Threads.start(() -> {
                throw new OutOfMemoryError("fake");
            }, "fita-test");
            assertNotNull(t);
            assertTrue(t.isDaemon());
            t.join(3000);
            assertFalse(t.isAlive());
            assertEquals(List.of(), escaped);
        } finally {
            Thread.setDefaultUncaughtExceptionHandler(before);
        }
    }

    // ----- the folder -----

    static void file(File dir, String name, String body) throws Exception {
        assertTrue(dir.isDirectory() || dir.mkdirs());
        Files.write(new File(dir, name).toPath(), bytes(body));
    }

    @Test
    void whatWasLeftOnTheDeviceLeavesFromOldestToNewest() throws Exception {
        File dir = new File(tmp, "queue");
        long now = System.currentTimeMillis();
        file(dir, (now - 1000) + "-0000000a-1-1.json", "new");
        file(dir, (now - 5000) + "-0000000b-3-2.json", "old");
        file(dir, (now + 2 * 24 * 3_600_000L) + "-0000000c-1-1.json", "from the future");
        file(dir, "something else.txt", "x");
        assertTrue(flush(lane(dir), 3000));
        assertEquals(List.of("old", "new"), sent);
        assertEquals(0, dir.list().length, "what is no longer any good was removed: " + Arrays.toString(dir.list()));
    }

    @Test
    void theFileAnotherThreadIsWritingIsNotDeleted() throws Exception {
        File dir = new File(tmp, "queue");
        long now = System.currentTimeMillis();
        file(dir, (now - 5000) + "-0000000a-3-1.json.tmp", "[from the previous launch");
        LaneDir lanes = new LaneDir(dir);
        String mine = (System.currentTimeMillis() + 1) + "-0000000b-3-1.json.tmp";
        file(dir, mine, "[the error that is closing the app");
        assertEquals(0, lanes.load().size());
        assertEquals(List.of(mine), Arrays.asList(dir.list()));
    }

    @Test
    void aFullFolderThrowsAwayTheOldestLowestLevelBatch() throws Exception {
        File dir = new File(tmp, "queue");
        long now = System.currentTimeMillis();
        file(dir, (now - 4000) + "-0000000a-3-1.json", "e".repeat(40));
        file(dir, (now - 3000) + "-0000000b-0-5.json", "1".repeat(40));
        file(dir, (now - 2000) + "-0000000c-0-7.json", "2".repeat(40));
        assertTrue(flush(lane(dir, new Lane.Limits(3, MB, MB, 100, 60_000, 1), LaneTest::comma), 3000));
        assertEquals(List.of("e".repeat(40), "2".repeat(40)), sent);
        assertEquals(5, dropped.get(), "it counts the batch's items, from the file name");
    }

    @Test
    void aMissingFileDoesNotBlockTheQueue() throws Exception {
        File dir = new File(tmp, "queue");
        LaneDir.Batch gone = new LaneDir(dir).save(bytes("x"), 1, 1);
        for (File f : dir.listFiles()) assertTrue(f.delete());
        assertEquals(null, gone.body());
        gone.discard(); // there is nothing left to delete
    }

    @Test
    void anItemLargerThanTheMemoryDoesNotTakeTheOthersWithIt() throws Exception {
        Lane l = lane(null, new Lane.Limits(1000, MB, 100, MB, 60_000, 1), LaneTest::comma);
        l.push(bytes("a"), 0);
        l.push(bytes("x".repeat(101)), 3);
        l.push(bytes("b"), 0);
        assertEquals(1, dropped.get());
        assertTrue(flush(l, 3000));
        assertEquals(Collections.singletonList("a,b"), new ArrayList<>(sent));
    }

    // ----- several requests at once (contract/sending.json) -----

    /** A Fita that answers when the test lets it, and counts how many requests are with it. */
    final class SlowFita {
        final AtomicInteger now = new AtomicInteger();
        final AtomicInteger most = new AtomicInteger();
        final Semaphore answers = new Semaphore(0);

        Lane lane(File dir) {
            LaneTest.this.lane = new Lane("test", new LaneDir(dir), new Lane.Limits(1, MB, MB, MB, 0, 4), items -> items.get(0), body -> {
                most.accumulateAndGet(now.incrementAndGet(), Math::max);
                answers.acquireUninterruptibly();
                now.decrementAndGet();
                sent.add(text(body));
                return result;
            }, new Lane.Watcher() {
                @Override
                public void refused(int status, String code) {}

                @Override
                public void dropped(int count) {
                    dropped.addAndGet(count);
                }
            }, device);
            return LaneTest.this.lane;
        }
    }

    @Test
    void aBurstGoesFourAtATimeAndEachOneOnce() throws Exception {
        SlowFita fita = new SlowFita();
        Lane l = fita.lane(new File(tmp, "queue"));
        for (int i = 0; i < 30; i++) l.push(bytes("e" + i), 3);
        assertTrue(eventually(() -> fita.now.get() == 4), "requests at once: " + fita.now.get());
        Thread.sleep(100);
        assertEquals(4, fita.most.get());
        fita.answers.release(100);
        assertTrue(flush(l, 5000));
        assertEquals(30, sent.size());
        assertEquals(30, new HashSet<>(sent).size());
        assertEquals(4, fita.most.get());
    }

    @Test
    void afterAFailureASingleRequestTriesAgain() throws Exception {
        SlowFita fita = new SlowFita();
        Lane l = fita.lane(new File(tmp, "queue"));
        result = Transport.RETRY;
        for (int i = 0; i < 8; i++) l.push(bytes("e" + i), 3);
        assertTrue(eventually(() -> fita.now.get() == 4));
        fita.answers.release(4);
        // the four that failed together count as one failure: the wait is the first one, of about a second
        assertTrue(eventually(() -> sent.size() == 4 && fita.now.get() == 1), "with Fita again: " + fita.now.get());
        Thread.sleep(200);
        assertEquals(1, fita.now.get());
        assertEquals(4, sent.size());
        result = Transport.SENT;
        fita.answers.release(100);
        assertTrue(flush(l, 5000));
        assertEquals(12, sent.size());
        assertEquals(0, dropped.get());
    }

    @Test
    void whatWasSavedBeforeTheQueueReadsItsFolderGoesOnce() throws Exception {
        // the app that closes on launch saves the error before the queue's thread has read what was left
        File dir = new File(tmp, "queue");
        CountDownLatch read = new CountDownLatch(1);
        Device slow = new Device(new Fakes.FakePlatform(null) {
            @Override
            public void senderThread() {
                try {
                    read.await();
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                }
            }
        });
        lane = new Lane("test", new LaneDir(dir), new Lane.Limits(1, MB, MB, MB, 0, 4), items -> items.get(0), body -> {
            sent.add(text(body));
            sleep(200); // time for a second copy, if there were one, to leave along with it
            return Transport.SENT;
        }, null, slow);
        lane.push(bytes("crash"), 3);
        lane.persistNow();
        read.countDown();
        assertTrue(flush(lane, 5000));
        assertEquals(Collections.singletonList("crash"), new ArrayList<>(sent));
    }
}
