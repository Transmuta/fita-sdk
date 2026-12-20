package sh.fita.android.ndk;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import sh.fita.android.FitaBridge;

/** The crashes previous launches left recorded: each one is sent, and the record is deleted. */
final class SavedCrashes {
    private static final int MAX_CRASHES = 10;
    private static final int MAX_BYTES = 256 * 1024;

    private SavedCrashes() {}

    /** Sends the records in these files, from newest to oldest. Never throws. */
    static void send(File[] files) {
        try {
            int sent = 0;
            for (Map.Entry<String, List<File>> process : byProcess(files).entrySet()) {
                List<File> records = process.getValue();
                // a file that is not a record, and a crash past the cap, are only removed from the device
                CrashFile crash = process.getKey().isEmpty() || sent >= MAX_CRASHES ? null : pick(records);
                // without the SDK to receive it, it stays for the next launch
                if (crash != null && !taken(crash)) continue;
                if (crash != null) sent++;
                for (File f : records) if (!f.delete()) f.deleteOnExit();
            }
        } catch (Throwable e) {
            // whatever is left stays for the next launch
        }
    }

    private static boolean taken(CrashFile c) {
        try {
            return FitaBridge.sendCrash(c.id, c.exception(), c.debugImages(), c.time, c.extra(), c.scope);
        } catch (Throwable e) {
            return true; // a record that breaks this would break the next time too: it leaves the device
        }
    }

    // The records of one process only differ in the last character of the id. What is not a record goes under "".
    private static Map<String, List<File>> byProcess(File[] files) {
        File[] sorted = files.clone();
        Arrays.sort(sorted, (a, b) -> Long.compare(b.lastModified(), a.lastModified()));
        Map<String, List<File>> out = new LinkedHashMap<>();
        for (File f : sorted) {
            String name = f.getName();
            String process = name.matches("[0-9a-f]{32}\\.txt") ? name.substring(0, 31) : "";
            List<File> same = out.get(process);
            if (same == null) {
                same = new ArrayList<>();
                out.put(process, same);
            }
            same.add(f);
        }
        return out;
    }

    /** The record that counts, among those of one process, or {@code null} if none can be read. */
    private static CrashFile pick(List<File> files) {
        List<CrashFile> records = new ArrayList<>();
        for (File f : files) {
            try {
                CrashFile c = CrashFile.parse(read(f));
                if (c == null) continue;
                c.id = f.getName().substring(0, 32);
                records.add(c);
            } catch (IOException | RuntimeException e) {
                // a record that cannot be read leaves the device
            }
        }
        return CrashFile.pick(records);
    }

    private static String read(File f) throws IOException {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        try (InputStream in = new FileInputStream(f)) {
            byte[] buf = new byte[8192];
            while (out.size() < MAX_BYTES) {
                int n = in.read(buf);
                if (n <= 0) break;
                out.write(buf, 0, n);
            }
        }
        return new String(out.toByteArray(), StandardCharsets.UTF_8);
    }
}
