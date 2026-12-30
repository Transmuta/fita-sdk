package sh.fita.android;

import java.io.File;
import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Locale;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * The folder of a queue ({@link Lane}): one file per batch, already in the format it is sent in. The name says
 * the rest, so that the next launch does not need to read the content:
 * {@code <when>-<random>-<priority>-<items>.json}.
 */
final class LaneDir {
    private static final long MAX_AGE_MS = 24L * 60 * 60 * 1000;
    private static final Pattern FILE = Pattern.compile("([0-9]{1,15})-([0-9a-f]{8})-([0-3])-([0-9]{1,4})\\.json(\\.tmp)?");
    private static final SecureRandom RANDOM = new SecureRandom();

    /** A batch that is ready: in the file (read when it is time to send) or, if it could not be written, in memory. */
    static final class Batch {
        private final File file;
        private final byte[] inMemory;
        private final long createdAt;
        boolean flying; // in a request that has not come back; the lock is the queue's
        final int priority;
        /** How many items. */
        final int count;
        /** How many bytes. */
        final long size;

        private Batch(File file, byte[] inMemory, long createdAt, int priority, int count, long size) {
            this.file = file;
            this.inMemory = inMemory;
            this.createdAt = createdAt;
            this.priority = priority;
            this.count = count;
            this.size = size;
        }

        boolean isSameFile(Batch other) {
            return file != null && file.equals(other.file);
        }

        /** What to send, or {@code null} if there is nothing: the batch is past 24 h, or the file is gone. */
        byte[] body() {
            if (System.currentTimeMillis() - createdAt > MAX_AGE_MS) return null;
            if (inMemory != null) return inMemory;
            return Disk.read(file, (int) Math.min(Integer.MAX_VALUE - 1, file.length() + 1));
        }

        /**
         * Removes it from the device. If the delete fails, the batch comes back on the next launch and is sent
         * again: better than losing it.
         */
        void discard() {
            if (file != null) file.delete();
        }
    }

    private final File dir; // null: nowhere to write
    private final long openedAt = System.currentTimeMillis();

    LaneDir(File dir) {
        this.dir = dir;
    }

    /** Is there a folder to read, with what was left from last time? */
    boolean exists() {
        return dir != null;
    }

    /** The batch saved on the device or, if that failed, in memory. */
    Batch save(byte[] body, int priority, int count) {
        long now = System.currentTimeMillis();
        String name = String.format(Locale.ROOT, "%d-%08x-%d-%d.json", now, RANDOM.nextInt(), priority, Math.min(count, 9999));
        boolean saved = dir != null && Disk.write(dir, name, body, true);
        return new Batch(saved ? new File(dir, name) : null, saved ? null : body, now, priority, count, body.length);
    }

    /** The batches left on the device, in no order. What is no longer any good is removed here. */
    List<Batch> load() {
        List<Batch> found = new ArrayList<>();
        File[] files = dir == null ? null : dir.listFiles();
        if (files == null) return found;
        long now = System.currentTimeMillis();
        for (File f : files) {
            Matcher m = FILE.matcher(f.getName());
            long created = m.matches() ? Long.parseLong(m.group(1)) : -1;
            boolean half = created >= 0 && m.group(5) != null;
            // being written right now by another thread (the app that crashes on launch): deleting it would
            // lose the error
            if (half && created >= openedAt) continue;
            if (half || created < 0 || now - created > MAX_AGE_MS || created - now > MAX_AGE_MS || !f.isFile()) {
                // the half-written file, the old batch and what does not belong to the queue
                f.delete();
                continue;
            }
            found.add(new Batch(f, null, created, Integer.parseInt(m.group(3)), Integer.parseInt(m.group(4)), f.length()));
        }
        return found;
    }

    /** Deletes everything in the folder. */
    void clear() {
        File[] files = dir == null ? null : dir.listFiles();
        if (files != null) for (File f : files) f.delete();
    }

    /** The queue's order: from oldest to newest. */
    static void sort(List<Batch> batches) {
        Collections.sort(batches, (a, b) -> Long.compare(a.createdAt, b.createdAt));
    }
}
