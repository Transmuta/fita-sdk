package sh.fita.android;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;

/** The SDK's files on the device. Nothing here throws: what cannot be written stays in memory. */
final class Disk {
    private Disk() {}

    /** The end of the name of a file that is still being written. */
    static final String HALF = ".tmp";

    /** The folder for one subject, or {@code null} without the SDK's folder. */
    static File sub(File root, String name) {
        return root == null ? null : new File(root, name);
    }

    /** Does the folder exist, or does it now? Another thread may create it at the same time. */
    static boolean make(File dir) {
        return dir.isDirectory() || dir.mkdirs() || dir.isDirectory();
    }

    /**
     * Writes the whole file, or nothing: under a temporary name, which only becomes the real one at the end.
     * {@code durable} waits for the device to confirm, for what must survive the app dying right now.
     */
    static boolean write(File dir, String name, byte[] body, boolean durable) {
        File half = new File(dir, name + HALF);
        try {
            if (!make(dir)) return false;
            try (FileOutputStream out = new FileOutputStream(half)) {
                out.write(body);
                if (durable) out.getFD().sync();
            }
            if (half.renameTo(new File(dir, name))) return true;
        } catch (IOException | RuntimeException e) {
            // the temporary one goes away, and the caller carries on with what it has in memory
        }
        half.delete();
        return false;
    }

    /** The first {@code limit} bytes of the file, or {@code null} if it could not be read. */
    static byte[] read(File f, int limit) {
        try (InputStream in = new FileInputStream(f)) {
            return Transport.read(in, limit);
        } catch (IOException | RuntimeException e) {
            return null;
        }
    }
}
