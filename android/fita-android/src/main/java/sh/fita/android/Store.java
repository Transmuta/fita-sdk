package sh.fita.android;

import java.io.File;
import java.nio.charset.StandardCharsets;

/**
 * What the SDK keeps on the device besides the queue: the device id, the visit and the last flags. One small
 * file per subject, in the SDK's folder, outside the backup (a backup restored on another device does not bring
 * along this one's id). Nothing here throws: without a folder, everything stays in memory.
 */
final class Store {
    private static final int MAX = 64 * 1024;
    private final File dir;

    Store(File dir) {
        this.dir = dir;
    }

    String read(String name) {
        byte[] raw = dir == null ? null : Disk.read(new File(dir, name), MAX + 1);
        return raw == null || raw.length > MAX ? null : new String(raw, StandardCharsets.UTF_8);
    }

    /** The saved JSON, or {@code null} if there is none, or it cannot be read. */
    Object readJson(String name) {
        return Json.parseOrNull(read(name));
    }

    void write(String name, String text) {
        if (dir != null) Disk.write(dir, name, text.getBytes(StandardCharsets.UTF_8), false);
    }

    void delete(String name) {
        if (dir != null) new File(dir, name).delete();
    }
}
